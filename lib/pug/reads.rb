# frozen_string_literal: true

require_relative "connect"
require_relative "errors"
require_relative "rpc"

module Pug
  # Reads run in the caller's control flow: they raise Pug::Error and are never retried.
  module Reads
    def self.call
      yield
    rescue Connect::Passthrough => e
      raise e.error, cause: e.error.cause
    rescue Error
      raise
    rescue StandardError => e
      raise Error, e.message
    end

    class Facade
      def initialize(rpc)
        @rpc = rpc
      end

      private

      def unary(name, request)
        Reads.call { @rpc.unary(name, request) }
      end
    end
  end

  class Profiles < Reads::Facade
    # What a server that knows a condition of list sends with its first page, and the release that has it first.
    CONDITIONS = { "funnel_condition" => ["funnel_counts", "v0.0.123"],
                   "path_condition" => ["path_counts", "v0.0.124"] }.freeze
    private_constant :CONDITIONS

    def get(id, include_bots: false)
      unary(:profiles_get, { id: id, **bots(include_bots) }).profile
    end

    def get_by_external_id(external_id, include_bots: false)
      unary(:profiles_get_by_external_id, { external_id: external_id, **bots(include_bots) }).profile
    end

    def delete(id)
      unary(:profiles_delete, { id: id })
    end

    # Auto-paginating: the server streams the pages of one request. The deadline covers the whole
    # stream, the block's time included; timeout (seconds) overrides the client's. Keywords other
    # than timeout are the request, given braceless; its page_size and page_token are ignored.
    # A server too old for funnel_condition or path_condition would list everybody, so with one of
    # them this raises before the first profile.
    def list(request = nil, timeout: nil, **fields, &block)
      return enum_for(:list, request, timeout: timeout, **fields) unless block

      Reads.call do
        if request && fields.any?
          raise ArgumentError, "list takes a request or keywords, not both: #{fields.keys.inspect}"
        end
        unless timeout.nil? || Connect.timeout?(timeout)
          raise ArgumentError, "timeout must be a positive number of seconds, got #{timeout.inspect}"
        end

        # page_size would end the stream after one page without handing back its next_page_token.
        message = Google::Protobuf.deep_copy(RPC.request(:profiles_list, request || fields))
        message.clear_page_size
        message.clear_page_token
        first = true
        @rpc.stream(:profiles_list, message, timeout: timeout) do |page|
          check_conditions(message, page) if first
          first = false
          page.profiles.each(&block)
        end
        # A server that knows a condition sends a page even when there is nobody to list.
        check_conditions(message, nil) if first
      end
    end

    private

    def check_conditions(request, first)
      CONDITIONS.each do |condition, (counts, version)|
        next if request[condition].nil? || first&.[](counts)

        raise Error, "this Pug server doesn't know #{condition} and would list everybody: " \
                     "update it to #{version} or later"
      end
    end

    def bots(include_bots)
      include_bots ? { include_bots: true } : {}
    end
  end

  class Activity < Reads::Facade
    def feed(request)
      unary(:activity_feed, request)
    end

    def event_explorer(request)
      unary(:activity_event_explorer, request)
    end

    def heatmap(request)
      unary(:activity_heatmap, request)
    end

    def profile_sessions(request)
      unary(:activity_profile_sessions, request)
    end

    def profile_stats(request)
      unary(:activity_profile_stats, request)
    end

    def filter_schema(request = nil)
      unary(:activity_filter_schema, request)
    end

    def property_values(request)
      unary(:activity_property_values, request)
    end
  end

  class Insights < Reads::Facade
    def query(request)
      unary(:insights_query, request)
    end

    def segment_users(request)
      unary(:insights_segment_users, request)
    end

    def filter_schema(request = nil)
      unary(:insights_filter_schema, request)
    end

    def property_values(request)
      unary(:insights_property_values, request)
    end
  end
end
