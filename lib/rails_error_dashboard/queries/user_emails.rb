# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # The label the dashboard shows for each of a set of host users: the
    # user's email, or "User #<id>" when there is no such user, no user model
    # is configured, or the host's model raises.
    #
    # One query on the host's user table for the whole set. The pages that
    # list users used to look each one up on its own, a query per row of a
    # table that isn't RED's (hardening-1-0-rc2/REQ-95). Callers pass only the
    # users they show.
    #
    # @example
    #   UserEmails.call([ 7, 9 ])
    #   # => { 7 => "ada@example.com", 9 => "User #9" }
    class UserEmails
      def self.call(user_ids)
        new(user_ids).call
      end

      def initialize(user_ids)
        @user_ids = Array(user_ids).compact.uniq
      end

      # @return [Hash] user id => email, or "User #<id>"
      def call
        emails = host_emails
        @user_ids.index_with { |user_id| emails[user_id.to_s] || "User ##{user_id}" }
      end

      private

      # { "id" => email } for the users the host has. The records are loaded,
      # not plucked, because `email` is the host model's method and need not
      # be a column.
      def host_emails
        user_model = RailsErrorDashboard.configuration.user_model
        return {} if user_model.blank? || @user_ids.empty?

        user_model.constantize.where(id: @user_ids).to_h { |user| [ user.id.to_s, user.email ] }
      rescue StandardError
        {}
      end
    end
  end
end
