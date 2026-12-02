# frozen_string_literal: true

# Workaround for https://github.com/teamcapybara/capybara/issues/2865
# Chrome 158 rejects the "*" origin that Capybara 3.40's Chrome reset! passes to
# Storage.clearDataForOrigin
module ChromeResetWithoutWildcard
  private

  def execute_cdp(cmd, params = {})
    return super unless cmd == "Storage.clearDataForOrigin" && params[:origin] == "*"

    super("Network.clearBrowserCookies")
    return unless params[:storageTypes].include?("local_storage")

    super(cmd, { origin: Capybara.current_session.server.base_url, storageTypes: "local_storage" })
  end
end

Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeResetWithoutWildcard)
