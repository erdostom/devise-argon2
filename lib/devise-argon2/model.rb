require 'argon2'

module Devise
  module Models
    module Argon2
      # Suppress the built-in query loggers for this execution context only.
      # Other subscribers still receive their normal instrumentation events.
      module RehashLogging
        def self.suppressed?
          Thread.current[:devise_argon2_rehash_logging_suppressed]
        end

        module ActiveRecordSubscriber
          def sql(event)
            super unless RehashLogging.suppressed?
          end
        end

        module MongoSubscriber
          def started(event)
            super unless RehashLogging.suppressed?
          end

          def succeeded(event)
            super unless RehashLogging.suppressed?
          end

          def failed(event)
            super unless RehashLogging.suppressed?
          end
        end
      end
      private_constant :RehashLogging

      def valid_password?(password)
        is_valid = hash_needs_update = false
        previous_hash = encrypted_password
        previous_salt = password_salt if migrate_hash_from_devise_argon2_v1?

        if ::Argon2::Password.valid_hash?(previous_hash)
          if previous_salt
            is_valid = ::Argon2::Password.verify_password(
              "#{password}#{previous_salt}#{self.class.pepper}",
              previous_hash
            )
            hash_needs_update = true
          else
            argon2_secret = (self.class.argon2_options[:secret] || self.class.pepper)
            is_valid = ::Argon2::Password.verify_password(
              password,
              previous_hash,
              argon2_secret
            )
            hash_needs_update = outdated_work_factors?(previous_hash)
          end
        else
          # Devise models are included in a fixed order, see
          # https://github.com/heartcombo/devise/blob/f6e73e5b5c8f519f4be29ac9069c6ed8a2343ce4/lib/devise/models.rb#L79.
          # Since we don't specify where this model should be inserted when we call add_module,
          # it will be inserted at the end, i.e. after DatabaseAuthenticatable (see
          # https://github.com/heartcombo/devise/blob/f6e73e5b5c8f519f4be29ac9069c6ed8a2343ce4/lib/devise.rb#L393). 
          # So we can call DatabaseAuthenticable's valid_password? with super.
          is_valid = super
          hash_needs_update = true
        end

        update_hash(password, previous_hash, previous_salt) if is_valid && hash_needs_update

        is_valid
      end

      def password=(new_password)
        self.password_salt = nil if migrate_hash_from_devise_argon2_v1?
        super
      end

      protected

      def password_digest(password)
        hasher_options = self.class.argon2_options.except(:migrate_from_devise_argon2_v1)
        hasher_options[:secret] ||= self.class.pepper
        hasher = ::Argon2::Password.new(hasher_options)
        hasher.create(password)
      end

      private

      def update_hash(password, previous_hash, previous_salt)
        attributes = { encrypted_password: password_digest(password) }
        conditions = { encrypted_password: previous_hash }
        if previous_salt
          conditions[:password_salt] = previous_salt
          attributes[:password_salt] = nil
        end

        if self.persisted?
          update_without_callbacks(attributes, conditions)
        else
          self.assign_attributes(attributes)
        end
      end

      # Only replace the hash that was verified, since a password change may
      # have been persisted by another request while authenticating.
      def update_without_callbacks(attributes, conditions)
        if defined?(Mongoid) && Mongoid.models.include?(self.class)
          without_rehash_logging(Mongo::Monitoring::CommandLogSubscriber, RehashLogging::MongoSubscriber) do
            update_mongoid_hash(attributes, conditions)
          end
        else
          without_rehash_logging(ActiveRecord::LogSubscriber, RehashLogging::ActiveRecordSubscriber) do
            update_active_record_hash(attributes, conditions)
          end
        end
      end

      def without_rehash_logging(subscriber, suppression)
        previous = Thread.current[:devise_argon2_rehash_logging_suppressed]
        subscriber.prepend(suppression) unless subscriber < suppression
        Thread.current[:devise_argon2_rehash_logging_suppressed] = true
        yield
      ensure
        Thread.current[:devise_argon2_rehash_logging_suppressed] = previous
      end

      def update_mongoid_hash(attributes, conditions)
        raise Mongoid::Errors::ReadonlyDocument.new(self.class) if readonly? && !Mongoid.legacy_readonly

        result = self.class.with(persistence_context) do |model|
          model.unscoped.where(atomic_selector).where(conditions).update(attributes)
        end
        return unless result.matched_count == 1

        attributes.each do |name, value|
          write_attribute(name, value)
          remove_change(database_field_name(name))
        end
      end

      def update_active_record_hash(attributes, conditions)
        _raise_readonly_record_error if readonly?
        attributes = attributes.transform_keys do |key|
          name = self.class.attribute_aliases[key.to_s] || key.to_s
          verify_readonly_attribute(name)
          name
        end

        # Use the same direct UPDATE as update_columns so a scope with ORDER
        # or LIMIT cannot move the hash condition into a stale subquery.
        if respond_to?(:_query_constraints_hash, true)
          constraints = _query_constraints_hash.merge(conditions)
          values = attributes.each_with_object({}) do |(name, value), result|
            result[name] = ActiveRecord::Relation::QueryAttribute.new(name, value, self.class.type_for_attribute(name))
          end
          affected_rows = self.class._update_record(values, constraints)
        elsif self.class.respond_to?(:_update_record) && respond_to?(:id_in_database)
          constraints = { self.class.primary_key => id_in_database }.merge(conditions)
          affected_rows = self.class._update_record(attributes, constraints)
        else
          affected_rows = self.class.unscoped.where(self.class.primary_key => id).where(conditions).update_all(attributes)
        end

        return unless affected_rows == 1

        attributes.each { |name, value| write_attribute(name, value) }
        clear_attribute_changes(attributes.keys)
      end

      def outdated_work_factors?(hash)
        hash_format = ::Argon2::HashFormat.new(hash)
        current_work_factors = {
          t_cost: hash_format.t_cost,
          m_cost: hash_format.m_cost,
          p_cost: hash_format.p_cost
        }
        current_work_factors != configured_work_factors
      end

      def configured_work_factors
        # Since version 2.3.0 the argon2 gem exposes the default work factors via constants, see
        # https://github.com/technion/ruby-argon2/commit/d62ecf8b4ec6b8c1651fade5a5ebdc856e8aef42
        work_factors = {
          t_cost: defined?(::Argon2::Password::DEFAULT_T_COST) ? ::Argon2::Password::DEFAULT_T_COST : 2,
          m_cost: defined?(::Argon2::Password::DEFAULT_M_COST) ? ::Argon2::Password::DEFAULT_M_COST : 16,
          p_cost: defined?(::Argon2::Password::DEFAULT_P_COST) ? ::Argon2::Password::DEFAULT_P_COST : 1
        }.merge(self.class.argon2_options.slice(:t_cost, :m_cost, :p_cost))

        # Since version 2.3.0 the argon2 gem supports defining work factors with named profiles, see
        # https://github.com/technion/ruby-argon2/commit/6312a8fb3a6c6c5e771a736572e63d47485e8613
        if self.class.argon2_options[:profile] && defined?(::Argon2::Profiles)
          work_factors.merge!(::Argon2::Profiles[self.class.argon2_options[:profile]])
        end

        work_factors[:m_cost] = (1 << work_factors[:m_cost])

        work_factors
      end

      def migrate_hash_from_devise_argon2_v1?
        self.class.argon2_options[:migrate_from_devise_argon2_v1] &&
          defined?(password_salt) &&
          password_salt
      end

      module ClassMethods
        Devise::Models.config(self, :argon2_options)
      end
    end
  end
end
