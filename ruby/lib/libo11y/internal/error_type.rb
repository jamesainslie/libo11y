# frozen_string_literal: true

module Libo11y
  module Internal
    # The error.type of an error.
    module ErrorType
      module_function

      # The name of the error's class. A class without a name, such as one
      # made with Class.new, gives the nearest ancestor that has one, so the
      # value is always a name and never an object's address.
      def of(error)
        error.class.ancestors.find { |ancestor| ancestor.is_a?(Class) && ancestor.name }.name
      end
    end
  end
end
