# frozen_string_literal: true

module Pug
  class Error < StandardError
    attr_reader :code

    def initialize(message = nil, code: nil)
      @code = code
      super(code ? [code, message].reject { |part| part.to_s.empty? }.join(": ") : message)
    end
  end

  class ClosedError < Error; end

  class QueueOverflowError < Error; end

  # The server can't serve what this release calls, by its answer to CheckCompatibility. The code
  # is :unimplemented, as the call itself would answer, and the message says why and links the
  # page on server compatibility.
  class IncompatibleError < Error; end
end
