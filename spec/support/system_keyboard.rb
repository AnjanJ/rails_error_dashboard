# frozen_string_literal: true

# Presses keys on whatever has focus, as a user at the keyboard does, without
# clicking anything first (hardening-1-0-rc2/T91, REQ-106).
#
# `find("body").send_keys` clicks the middle of the body before it types
# (Cuprite clicks any node that doesn't hold the selection), with the
# modifiers held. Which element is under that point depends on the window:
# at 1400x900 it was an error row's link, and Ctrl+A opened the error. The
# suite had run at 1400x1400 only because its driver options never applied.
#
#   press_keys(:control, "a")    # Ctrl+A
#   press_keys("/")
module SystemKeyboard
  def press_keys(*keys)
    page.driver.browser.keyboard.type(keys)
  end
end

RSpec.configure do |config|
  config.include SystemKeyboard, type: :system
end
