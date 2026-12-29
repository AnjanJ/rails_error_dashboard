# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-104. The pages that list users read their e-mails
# from the same model an error's own `user` is a row of: the one named in
# config.user_model, or ::User when the setting is unset. Before, they read
# config.user_model only, so a host that left the setting unset saw
# "User #7" on the lists while the error page showed that user's e-mail.
RSpec.describe RailsErrorDashboard::Queries::UserEmails do
  let(:config) { RailsErrorDashboard.configuration }

  after { RailsErrorDashboard.reset_configuration! }

  # The host's user model, with the users it has. Records every lookup.
  def host_users(emails)
    HostUserDouble.build(emails)
  end

  it "reads the model named in config.user_model, in one lookup" do
    stub_const("HostMember", host_users(7 => "ada@example.com", 9 => "grace@example.com"))
    config.user_model = "HostMember"

    expect(described_class.call([ 7, 9, 11 ])).to eq(7 => "ada@example.com", 9 => "grace@example.com", 11 => "User #11")
    expect(HostMember.lookups).to eq([ [ 7, 9, 11 ] ])
  end

  it "reads ::User when the setting is left unset" do
    stub_const("User", host_users(7 => "ada@example.com"))
    config.user_model = nil

    expect(described_class.call([ 7, 9 ])).to eq(7 => "ada@example.com", 9 => "User #9")
    expect(User.lookups).to eq([ [ 7, 9 ] ])
  end

  it "reads the model the setting names, not ::User, when the host has both" do
    stub_const("User", host_users(7 => "wrong@example.com"))
    stub_const("HostMember", host_users(7 => "ada@example.com"))
    config.user_model = "HostMember"

    expect(described_class.call([ 7 ])).to eq(7 => "ada@example.com")
    expect(User.lookups).to eq([])
  end

  it "takes a name written with a leading ::" do
    stub_const("HostMember", host_users(7 => "ada@example.com"))
    config.user_model = "::HostMember"

    expect(described_class.call([ 7 ])).to eq(7 => "ada@example.com")
  end

  it "takes the class itself for the setting" do
    stub_const("HostMember", host_users(7 => "ada@example.com"))
    config.user_model = HostMember

    expect(described_class.call([ 7 ])).to eq(7 => "ada@example.com")
  end

  it "labels every user by id where the host has no user model" do
    config.user_model = nil

    expect(defined?(::User)).to be_nil
    expect(described_class.call([ 7, 9 ])).to eq(7 => "User #7", 9 => "User #9")
  end

  it "labels every user by id where the setting names a class that isn't there" do
    config.user_model = "GhostUser"

    expect(described_class.call([ 7 ])).to eq(7 => "User #7")
  end

  it "labels every user by id where the class named can't be asked for rows" do
    stub_const("HostMember", Class.new)
    config.user_model = "HostMember"

    expect(described_class.call([ 7 ])).to eq(7 => "User #7")
  end

  it "labels every user by id, and raises nothing, when the host's model raises" do
    model = host_users(7 => "ada@example.com")
    model.define_singleton_method(:where) { |**| raise ActiveRecord::ConnectionNotEstablished, "users are elsewhere" }
    stub_const("HostMember", model)
    config.user_model = "HostMember"

    expect(described_class.call([ 7 ])).to eq(7 => "User #7")
  end

  it "asks nothing for no users" do
    stub_const("HostMember", host_users(7 => "ada@example.com"))
    config.user_model = "HostMember"

    expect(described_class.call([])).to eq({})
    expect(described_class.call([ nil ])).to eq({})
    expect(HostMember.lookups).to eq([])
  end
end
