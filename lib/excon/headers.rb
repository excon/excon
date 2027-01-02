# frozen_string_literal: true
module Excon
  class Headers < Hash

    SENTINEL = {}.freeze # frozen so that other Ractors can read it

    alias_method :raw_writer, :[]=
    alias_method :raw_reader, :[]
    if SENTINEL.respond_to?(:assoc)
      alias_method :raw_assoc, :assoc
    end
    alias_method :raw_delete, :delete
    alias_method :raw_fetch, :fetch
    alias_method :raw_has_key?, :has_key?
    alias_method :raw_include?, :include?
    alias_method :raw_key?, :key?
    alias_method :raw_member?, :member?
    alias_method :raw_merge, :merge
    alias_method :raw_merge!, :merge!
    alias_method :raw_rehash, :rehash
    alias_method :raw_store, :store
    alias_method :raw_values_at, :values_at

    def self.[](*args)
      # Hash[*args] would discard earlier writes to an exact key before
      # we could resolve them against writes in another letter case.
      if args.size.even?
        pairs = args.each_slice(2)
      else
        hash = Hash[*args] # also validates an array of pairs
        return new.update(hash) unless args.first.is_a?(Array)

        pairs = args.first
      end
      pairs.each_with_object(new) { |(key, value), headers| headers[key] = value }
    end

    def initialize
      super
      @downcased = {}
    end

    def initialize_copy(other)
      super
      @downcased = @downcased.dup
    end

    def [](key)
      @downcased[key.to_s.downcase]
    end

    def []=(key, value)
      name = key.to_s.downcase
      # Keep the first spelling and position, as for a repeated response header.
      key = each_key.find { |stored| stored.to_s.downcase == name } || key if @downcased.key?(name) && !raw_key?(key)
      raw_writer(key, value)
      @downcased[name] = value
    end
    alias_method :store, :[]=

    if SENTINEL.respond_to? :assoc
      def assoc(obj)
        @downcased.assoc(obj.to_s.downcase)
      end
    end

    def delete(key, &proc)
      downcased_key = key.to_s.downcase
      keys.each { |k| raw_delete(k) if k.to_s.downcase == downcased_key }
      @downcased.delete(downcased_key, &proc)
    end

    def fetch(key, default = SENTINEL, &block)
      downcased_key = key.to_s.downcase
      return @downcased[downcased_key] if @downcased.has_key?(downcased_key)

      # raw_fetch handles a missing key, so the block gets it as given
      return raw_fetch(key, &block) if block
      return default unless default.equal?(SENTINEL)

      Excon.display_warning(
        "Excon::Headers#fetch returned nil for the missing header #{key.inspect}. " \
        'A future major version will raise KeyError. Use fetch(key, nil) or [] to keep getting nil.'
      )
      nil
    end

    # raw_fetch handles a missing key, so the block and KeyError get it as given
    def fetch_values(*keys, &block)
      keys.map { |key| key?(key) ? self[key] : raw_fetch(key, &block) }
    end

    def has_key?(key)
      raw_key?(key) || @downcased.has_key?(key.to_s.downcase)
    end
    alias_method :include?, :has_key?
    alias_method :key?, :has_key?
    alias_method :member?, :has_key?

    # Hash#dig reads the stored keys directly, without calling #[]
    def dig(key, *rest)
      @downcased.dig(key.to_s.downcase, *rest)
    end

    def except(*keys)
      downcased_keys = keys.map { |key| key.to_s.downcase }
      reject { |key, _| downcased_keys.include?(key.to_s.downcase) }
    end

    # Keep the stored spelling, in the order the keys were given
    def slice(*keys)
      keys.each_with_object({}) do |key, result|
        downcased_key = key.to_s.downcase
        each_pair { |k, v| result[k] = v if k.to_s.downcase == downcased_key }
      end
    end

    def merge(...)
      dup.update(...)
    end

    def rehash
      @downcased.rehash
      raw_rehash
    end

    def values_at(*keys)
      @downcased.values_at(*keys.map {|key| key.to_s.downcase})
    end

    def clear
      super
    ensure
      rebuild_downcased
    end

    def compact!
      super
    ensure
      rebuild_downcased
    end

    def delete_if(&block)
      super
    ensure
      rebuild_downcased
    end

    def keep_if(&block)
      super
    ensure
      rebuild_downcased
    end

    def reject!(&block)
      super
    ensure
      rebuild_downcased
    end

    def replace(other)
      super
    ensure
      rebuild_downcased
    end

    def select!(&block)
      super
    ensure
      rebuild_downcased
    end
    alias_method :filter!, :select!

    def shift
      super
    ensure
      rebuild_downcased
    end

    def transform_keys!(mapping = SENTINEL)
      return super() if mapping.equal?(SENTINEL) && !block_given?

      mapping = mapping.to_hash
      names = {}
      super() do |key|
        renamed = mapping.fetch(key) { block_given? ? yield(key) : key }
        names[renamed.to_s.downcase] ||= renamed
      end
    ensure
      rebuild_downcased
    end

    def transform_values!(&block)
      super
    ensure
      rebuild_downcased
    end

    def update(*other_hashes, &block)
      other_hashes.each do |other_hash|
        other_hash.to_hash.each_pair do |key, value|
          value = block.call(key, self[key], value) if block && key?(key)
          self[key] = value
        end
      end
      self
    end

    alias merge! update

    private

    # Callers rebuild in an ensure, as a block can change some entries and then
    # break or raise
    def rebuild_downcased
      @downcased = {}
      each_pair do |key, value|
        @downcased[key.to_s.downcase] = value
      end

      # Hash#replace and #transform_keys! can introduce duplicates without
      # calling []=. Replay those entries in order so the last value wins.
      return if size == @downcased.size

      entries = to_a
      clear
      entries.each { |key, value| self[key] = value }
    end
  end
end
