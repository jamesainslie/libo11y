# frozen_string_literal: true

module Libo11y
  # Wide event accumulator attached to the current Fiber/execution context.
  class Record
    def initialize
      @mutex = Mutex.new
      @attrs = {}
      @origins = ObjectSpace::WeakMap.new
    end

    def set(key, value)
      @mutex.synchronize { @attrs[key.to_s] = value }
      self
    end

    def set_all(hash) # rubocop:disable Naming/AccessorMethodName -- it merges into the record and returns it, as set does
      return self if hash.nil?

      @mutex.synchronize do
        @origins[hash] = true if hash.is_a?(Hash)
        hash.each { |k, v| @attrs[k.to_s] = v }
      end
      self
    end

    def add(key, delta = 1)
      k = key.to_s
      @mutex.synchronize do
        cur = @attrs[k]
        @attrs[k] = (cur.is_a?(Numeric) ? cur : 0) + delta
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

      k = key.to_s
      @mutex.synchronize do
        current = @attrs[k]
        @attrs[k] = candidate unless current.is_a?(Float) && current >= candidate
      end
      self
    end

    def attributes
      @mutex.synchronize { @attrs.dup }
    end

    def emit_event(telemetry, name, extra = nil)
      merged, origins = @mutex.synchronize { [@attrs.dup, @origins.keys] }
      if extra
        origins << extra if extra.is_a?(Hash)
        extra.each { |k, v| merged[k.to_s] = v }
      end
      telemetry.emit_event_with_origins(name, merged, origins)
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
