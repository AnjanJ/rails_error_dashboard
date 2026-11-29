# frozen_string_literal: true

require "rails_helper"

# The dashboard's single-key shortcuts ran whatever modifier was held and
# wherever focus was: Ctrl+A (select all) and Cmd+A went to Analytics, Cmd+S
# (save) toggled the sidebar and was swallowed, and typing "a" into a <select>
# left the page.
RSpec.describe "Keyboard shortcuts", type: :system do
  let!(:application) { create(:application) }
  let!(:error_log) { create(:error_log, application: application) }

  # Records each keydown on window in the bubble phase, after the dashboard's
  # document listeners have run. Every shortcut calls preventDefault before it
  # acts, so `prevented` says whether one handled the key, and the modifier
  # flags prove the key reached the page as sent.
  def record_keys
    page.execute_script(<<~JS)
      window.__redKeys = [];
      window.addEventListener('keydown', function(e) {
        window.__redKeys.push({ key: e.key, ctrl: e.ctrlKey, meta: e.metaKey, alt: e.altKey,
                                tag: e.target.tagName, prevented: e.defaultPrevented });
      });
    JS
  end

  def recorded_keys
    keys = page.evaluate_script("window.__redKeys")
    expect(keys).to be_an(Array), "the page was replaced: now at #{page.current_path}"
    keys
  end

  def sidebar_collapsed?
    page.evaluate_script("document.getElementById('sidebar').classList.contains('collapsed')")
  end

  def open_error_list
    visit_dashboard("/errors")
    wait_for_page_load
    record_keys
  end

  # A navigation started by a shortcut would replace the page and its recorder.
  def expect_still_on_error_list
    sleep 0.3
    expect(page).to have_current_path(%r{/error_dashboard/errors\z})
    expect(page.evaluate_script("Array.isArray(window.__redKeys)")).to be(true)
  end

  describe "with a modifier held (hardening-1-0-rc2/REQ-40)" do
    { "Ctrl" => :control, "Meta" => :meta, "Alt" => :alt }.each do |name, modifier|
      flag = { control: "ctrl", meta: "meta", alt: "alt" }.fetch(modifier)

      it "#{name}+A stays on the page" do
        open_error_list

        find("body").send_keys([ modifier, "a" ])

        keydown = recorded_keys.find { |k| k["key"].casecmp?("a") }
        expect(keydown).to include(flag => true, "prevented" => false)
        expect_still_on_error_list
      end

      it "#{name}+S leaves the sidebar as it was" do
        open_error_list
        before = sidebar_collapsed?

        find("body").send_keys([ modifier, "s" ])

        keydown = recorded_keys.find { |k| k["key"].casecmp?("s") }
        expect(keydown).to include(flag => true, "prevented" => false)
        expect(sidebar_collapsed?).to eq(before)
      end
    end

    it "Ctrl+/ leaves focus where it was" do
      open_error_list

      find("body").send_keys([ :control, "/" ])

      expect(recorded_keys.find { |k| k["key"] == "/" }).to include("ctrl" => true, "prevented" => false)
      expect(page.evaluate_script("document.activeElement.id")).not_to eq("globalSearch")
    end
  end

  describe "in a <select> (hardening-1-0-rc2/REQ-41)" do
    it "typing a stays on the page" do
      open_error_list
      click_button I18n.t("red.errors.index.filters.more")
      select_box = find("select#error_type")

      select_box.send_keys("a")

      expect(recorded_keys.find { |k| k["key"] == "a" }).to include("tag" => "SELECT", "prevented" => false)
      expect_still_on_error_list
    end

    it "typing s leaves the sidebar as it was" do
      open_error_list
      click_button I18n.t("red.errors.index.filters.more")
      before = sidebar_collapsed?

      find("select#error_type").send_keys("s")

      expect(recorded_keys.find { |k| k["key"] == "s" }).to include("tag" => "SELECT", "prevented" => false)
      expect(sidebar_collapsed?).to eq(before)
    end
  end

  # A symbol typed with AltGr (Ctrl+Alt on Windows) or Option (Alt on macOS) is
  # the symbol: Brazil's ABNT2 layout types / and ? with AltGr on keyboards
  # without its extra key.
  describe "a symbol typed with AltGr or Option (hardening-1-0-rc2/REQ-40)" do
    { "Ctrl+Alt (AltGr on Windows)" => [ :control, :alt ], "Alt (Option on macOS)" => [ :alt ] }.each do |name, modifiers|
      it "/ with #{name} focuses the search" do
        open_error_list

        find("body").send_keys([ *modifiers, "/" ])

        expect(recorded_keys.find { |k| k["key"] == "/" }).to include("alt" => true)
        expect(page.evaluate_script("document.activeElement.id")).to eq("globalSearch")
      end

      it "? with #{name} opens the shortcuts list" do
        open_error_list

        find("body").send_keys([ *modifiers, "?" ])

        expect(page).to have_css("#keyboardShortcutsModal.show")
      end
    end
  end

  describe "a plain key (hardening-1-0-rc2/REQ-40)" do
    it "a goes to Analytics" do
      open_error_list

      find("body").send_keys("a")

      expect(page).to have_current_path(%r{/error_dashboard/errors/analytics})
    end

    it "s toggles the sidebar" do
      open_error_list
      before = sidebar_collapsed?

      find("body").send_keys("s")

      expect(sidebar_collapsed?).to eq(!before)
    end
  end
end
