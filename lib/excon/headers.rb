# frozen_string_literal: true
module Excon
  class Headers < Hash

    SENTINEL = {}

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
      new.merge!(Hash[*args])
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
      raw_writer(key, value)
      @downcased[key.to_s.downcase] = value
    end
    alias_method :store, :[]=

    if SENTINEL.respond_to? :assoc
      def assoc(obj)
        @downcased.assoc(obj.downcase)
      end
    end

    def delete(key, &proc)
      downcased_key = key.to_s.downcase
      keys.each { |k| raw_delete(k) if k.to_s.downcase == downcased_key }
      @downcased.delete(downcased_key, &proc)
    end

    def fetch(key, default = nil, &proc)
      if proc
        @downcased.fetch(key.to_s.downcase, &proc)
      else
        @downcased.fetch(key.to_s.downcase, default)
      end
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

    # Returns every spelling of each key, in the order the keys were given
    def slice(*keys)
      keys.each_with_object({}) do |key, result|
        downcased_key = key.to_s.downcase
        each_pair { |k, v| result[k] = v if k.to_s.downcase == downcased_key }
      end
    end

    def merge(other_hash)
      self.dup.merge!(other_hash)
    end

    def merge!(other_hash)
      other_hash.each do |key, value|
        self[key] = value
      end
      raw_merge!(other_hash)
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

    def transform_keys!(*args, &block)
      super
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

    private

    # Callers rebuild in an ensure, as a block can change some entries and then
    # break or raise
    def rebuild_downcased
      @downcased = {}
      each_pair do |key, value|
        @downcased[key.to_s.downcase] = value
      end
    end
  end
end
