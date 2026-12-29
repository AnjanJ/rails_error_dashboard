# frozen_string_literal: true

# A stand-in for the HOST's user model, for specs of the pages that list users
# (hardening-1-0-rc2/REQ-95). The users are the host's rows, not RED's, and the
# dummy app has no user table; creating one inside an example would commit on
# MySQL (REQ-90). This class answers what RED asks of the host's model,
# `where(id:)`, from rows held in memory, and records every lookup, so an
# example can say how many times the host's table was asked and for whom.
#
#   stub_const("QueryGrowthHostUser", HostUserDouble.build(7 => "ada@example.com"))
#   RailsErrorDashboard.configuration.user_model = "QueryGrowthHostUser"
#   ...
#   QueryGrowthHostUser.lookups  # => [[7, 9]]
module HostUserDouble
  Row = Struct.new(:id, :email)

  # @param emails [Hash] user id => email, the users the host has
  def self.build(emails = {})
    Class.new do
      class << self
        attr_accessor :lookups, :rows

        def where(id:)
          ids = Array(id)
          lookups << ids
          rows.select { |row| ids.map(&:to_s).include?(row.id.to_s) }
        end
      end

      self.lookups = []
      self.rows = emails.map { |id, email| Row.new(id, email) }
    end
  end
end
