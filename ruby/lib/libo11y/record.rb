# frozen_string_literal: true

require_relative "internal/policy"

module Libo11y
  # Wide event accumulator attached to the current Fiber/execution context.
  class Record
    def initialize
      @mutex = Mutex.new
      @attrs = {}
      @origin_of = {}
    end

    def set(key, value)
      sk = Internal::SensitivityPolicy.normalize_key(key)
      @mutex.synchronize do
        @attrs[sk] = value
        @origin_of.delete(sk)
      end
      self
    end

    def set_all(hash) # rubocop:disable Naming/AccessorMethodName -- it merges into the record and returns it, as set does
      return self if hash.nil?

      origin = hash.is_a?(Hash) ? hash : nil
      @mutex.synchronize do
        hash.each do |k, v|
          sk = Internal::SensitivityPolicy.normalize_key(k)
          @attrs[sk] = v
          if origin
            @origin_of[sk] = origin
          else
            @origin_of.delete(sk)
          end
        end
      end
      self
    end

    def add(key, delta = 1)
      k = Internal::SensitivityPolicy.normalize_key(key)
      @mutex.synchronize do
        cur = @attrs[k]
        @attrs[k] = (cur.is_a?(Numeric) ? cur : 0) + delta
        @origin_of.delete(k)
      end
      self
    end

    # Keeps the larger of the value under key and value, as a Float: the
    # slowest downstream call of a request, for example. NaN is ignored. The
    # rule is Go's Record.Max: a Float under the key that is at least as
    # large stays as it is, and anything else under the key, an Integer set
    # by add included, is replaced.
    #
    # @raise [ArgumentError] for a value that is not a real number
    def max(key, value)
      # Complex is a Numeric too, and has no order.
      raise ArgumentError, "libo11y: max takes a real number, got #{value.inspect}" unless value.is_a?(Numeric) && value.real?

      candidate = value.to_f
      return self if candidate.nan?

      k = Internal::SensitivityPolicy.normalize_key(key)
      @mutex.synchronize do
        current = @attrs[k]
        unless current.is_a?(Float) && current >= candidate
          @attrs[k] = candidate
          @origin_of.delete(k)
        end
      end
      self
    end

    def attributes
      @mutex.synchronize { @attrs.dup }
    end

    def emit_event(telemetry, name, extra = nil)
      merged, origins = @mutex.synchronize { [@attrs.dup, @origin_of.dup] }
      if extra
        extra_origin = extra.is_a?(Hash) ? extra : nil
        extra.each do |k, v|
          sk = Internal::SensitivityPolicy.normalize_key(k)
          merged[sk] = v
          if extra_origin
            origins[sk] = extra_origin
          else
            origins.delete(sk)
          end
        end
      end
      event_name = name.to_s
      telemetry.logger.log_with_attrs(::Logger::INFO, event_name, merged, event_name: event_name, force: true, key_origins: origins)
    end
  end

  RECORD_FIBER_KEY = :libo11y_current_record
  private_constant :RECORD_FIBER_KEY

  def self.current_record
    Thread.current[RECORD_FIBER_KEY]
  end

  # Runs the block with a new Record as the current one, and yields it.
  # Returns the block's value.
  #
  # @raise [ArgumentError] without a block
  def self.start_record
    raise ArgumentError, "libo11y: start_record needs a block" unless block_given?

    record = Record.new
    with_record(record) { yield record }
  end

  # Runs the block with record as the current one again, as the Rack
  # middleware does while a response body is produced.
  #
  # @api private
  def self.with_record(record)
    previous = Thread.current[RECORD_FIBER_KEY]
    Thread.current[RECORD_FIBER_KEY] = record
    begin
      yield
    ensure
      Thread.current[RECORD_FIBER_KEY] = previous
    end
  end
end
