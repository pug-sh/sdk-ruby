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

  # Tags the error a redirect answers with. Net::HTTP doesn't follow one, so the endpoint is
  # misconfigured: a call reports it as unimplemented, as it does a wrong path, and the gate
  # counts it as a failure rather than as a server older than CheckCompatibility.
  module Redirect; end
  private_constant :Redirect
end
