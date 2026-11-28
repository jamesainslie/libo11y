# frozen_string_literal: true

module Libo11y
  module Internal
    # An inspect that shows the class and nothing else. Ruby's own prints
    # every instance variable, and those of libo11y's objects lead to the
    # OTLP exporters, whose headers and endpoints may hold credentials, and
    # to the PII hash key. An error message, a debugger or a stray log line
    # inspects whatever it is given.
    module QuietInspect
      def inspect
        "#<#{self.class.name}>"
      end

      def pretty_print(printer)
        printer.text(inspect)
      end
    end
  end
end
