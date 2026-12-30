---
layout: default
title: "Notification Configuration Guide"
order: 4
---

# Notification Configuration Guide

Rails Error Dashboard supports multiple notification backends to alert your team when errors occur.

## Available Notification Backends

- ✅ **Email** - Send error notifications via email
- ✅ **Slack** - Post errors to Slack channels
- ✅ **Discord** - Post errors to Discord channels
- ✅ **Telegram** - Post errors to a Telegram chat, group or channel
- ✅ **PagerDuty** - Create incidents for critical errors
- ✅ **Webhooks** - Send to any custom webhook URL

Every backend needs Active Job, and email needs Action Mailer too. An app made with `rails new --minimal` loads neither: RED turns the backends off at boot and logs one line for each missing framework. To use them, add `require "active_job/railtie"` to `config/application.rb`, and `require "action_mailer/railtie"` for email.

---

## Email Notifications

Send error notifications via email to your team.

### Configuration

```ruby
# config/initializers/rails_error_dashboard.rb
RailsErrorDashboard.configure do |config|
  config.enable_email_notifications = true
  config.notification_email_recipients = ['dev-team@example.com', 'alerts@example.com']
  config.notification_email_from = 'errors@yourapp.com'
end
```

### Environment Variables

```bash
# .env
ERROR_NOTIFICATION_EMAILS=dev-team@example.com,alerts@example.com
ERROR_NOTIFICATION_FROM=errors@yourapp.com
```

---

## Slack Notifications

Post error notifications to Slack channels using webhooks.

### Setup

1. Create a Slack webhook:
   - Go to https://api.slack.com/apps
   - Create an app → Incoming Webhooks
   - Activate webhooks and add to channel
   - Copy the webhook URL

2. Configure:

```ruby
# config/initializers/rails_error_dashboard.rb
RailsErrorDashboard.configure do |config|
  config.enable_slack_notifications = true
  config.slack_webhook_url = ENV['SLACK_WEBHOOK_URL']
end
```

### Environment Variables

```bash
# .env
SLACK_WEBHOOK_URL=https://hooks.slack.com/services/YOUR/WEBHOOK/URL
```

---

## Discord Notifications (NEW)

Post rich error notifications to Discord channels with color-coded severity.

### Setup

1. Create a Discord webhook:
   - Open Discord → Server Settings → Integrations → Webhooks
   - Click "New Webhook"
   - Choose channel and copy webhook URL

2. Configure:

```ruby
# config/initializers/rails_error_dashboard.rb
RailsErrorDashboard.configure do |config|
  config.enable_discord_notifications = true
  config.discord_webhook_url = ENV['DISCORD_WEBHOOK_URL']
end
```

### Environment Variables

```bash
# .env
DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/YOUR/WEBHOOK/URL
```

### Discord Message Format

Discord notifications include:
- **Title**: Error type and severity icon (🚨)
- **Description**: Error message (truncated to 200 chars)
- **Color**: Severity-based (Red=Critical, Orange=High, Yellow=Medium, Gray=Low)
- **Fields**:
  - Platform (iOS/Android/API)
  - Environment (production/staging)
  - Occurrences count
  - Controller & Action
  - First seen timestamp
  - Backtrace location
- **Footer**: "Rails Error Dashboard"
- **Timestamp**: When error occurred

---

## Telegram Notifications

Post error notifications to a Telegram chat, group or channel through the Bot API. No gem dependency: one HTTPS POST per notification.

### Setup

1. Create a bot: open a chat with [@BotFather](https://t.me/BotFather), send `/newbot`, and copy the token it gives you (it looks like `123456789:AAF...`).
2. Find the chat id:
   - For a **group or channel**, add the bot as a member (channels: as an administrator, so it can post), send one message there, then open `https://api.telegram.org/bot<TOKEN>/getUpdates` in a browser and read `chat.id` from the JSON. Group and channel ids are negative numbers such as `-1001234567890`.
   - A **public channel** can also be addressed by username: `@yourchannel`.
   - For a **private chat** with yourself, message the bot first, then read `chat.id` from `getUpdates` the same way.
3. Configure:

```ruby
# config/initializers/rails_error_dashboard.rb
RailsErrorDashboard.configure do |config|
  config.enable_telegram_notifications = true
  config.telegram_bot_token = ENV['TELEGRAM_BOT_TOKEN']
  config.telegram_chat_id = ENV['TELEGRAM_CHAT_ID']
end
```

### Environment Variables

```bash
# .env
TELEGRAM_BOT_TOKEN=123456789:AAF...
TELEGRAM_CHAT_ID=-1001234567890
# Only for a local Bot API server or a proxy; defaults to https://api.telegram.org
# TELEGRAM_API_BASE_URL=https://api.telegram.org
```

The bot token is a credential: the Settings page shows it only as **Set** / **Not set**, `Configuration#inspect` masks it, and RED redacts it from every log line (it is part of the request URL, so a failed request would otherwise print it).

### Telegram Message Format

One message per error, in Telegram's HTML parse mode (every value is escaped, so an error message containing `<` or `&` cannot break the formatting):
- **Heading** and the error class in bold
- **Error message** in a code span (truncated to 500 characters)
- **Fields**: Application, Environment (when known), Platform, Occurrences, Controller, Action, First Seen, Location (first backtrace line)
- **Link** to the error in the dashboard (link preview disabled)

Storm and burst-summary messages, and baseline anomaly alerts, go to Telegram too, like Slack and Discord. A message Telegram rejects (wrong chat id, bot removed from the group) is logged with Telegram's own description, for example `Bad Request: chat not found`.

---

## PagerDuty Notifications (NEW)

Create PagerDuty incidents for **critical errors only** to alert on-call engineers.

### Setup

1. Get PagerDuty Integration Key:
   - Go to PagerDuty → Services
   - Select your service → Integrations
   - Add "Events API V2" integration
   - Copy the Integration Key

2. Configure:

```ruby
# config/initializers/rails_error_dashboard.rb
RailsErrorDashboard.configure do |config|
  config.enable_pagerduty_notifications = true
  config.pagerduty_integration_key = ENV['PAGERDUTY_INTEGRATION_KEY']

  # Optional: Set dashboard URL for links in PagerDuty
  config.dashboard_base_url = 'https://yourapp.com'
end
```

### Environment Variables

```bash
# .env
PAGERDUTY_INTEGRATION_KEY=your_integration_key_here
DASHBOARD_BASE_URL=https://yourapp.com
```

### Behavior

**Important**: PagerDuty notifications only trigger for **CRITICAL severity errors**:

- `SecurityError`
- `NoMemoryError`
- `SystemStackError`
- `SignalException`
- `ActiveRecord::StatementInvalid`

This prevents alert fatigue from non-critical errors.

### PagerDuty Incident Format

- **Summary**: "Critical Error: {ErrorType} in {Platform}"
- **Severity**: critical
- **Source**: Controller#action or request URL
- **Component**: Controller name
- **Custom Details**:
  - Full error message
  - Controller & action
  - Platform & environment
  - Occurrence count
  - First/last seen timestamps
  - Request URL
  - Backtrace (first 10 lines)
  - Error ID
- **Link**: Direct link to error in dashboard

---

## Webhook Notifications (NEW)

Send error notifications to custom webhook URLs for integration with any service.

### Setup

Configure one or multiple webhook URLs:

```ruby
# config/initializers/rails_error_dashboard.rb
RailsErrorDashboard.configure do |config|
  config.enable_webhook_notifications = true
  config.webhook_urls = [
    'https://your-service.com/webhook',
    'https://another-service.com/errors'
  ]

  # Or single webhook:
  # config.webhook_urls = 'https://your-service.com/webhook'
end
```

### Environment Variables

```bash
# .env (comma-separated for multiple URLs)
WEBHOOK_URLS=https://service1.com/webhook,https://service2.com/webhook
```

### Webhook Payload

Webhooks receive a JSON payload with complete error details. This is `error.created`; the [Webhook contract](/rails_error_dashboard/docs/reference/webhooks/) has every event and field:

```json
{
  "version": 1,
  "event": "error.created",
  "timestamp": "2024-12-24T10:30:45Z",
  "error": {
    "id": 123,
    "application": "My App",
    "type": "NoMethodError",
    "message": "undefined method `name' for nil:NilClass",
    "severity": "high",
    "platform": "iOS",
    "environment": "production",
    "controller": "UsersController",
    "action": "show",
    "occurrence_count": 5,
    "first_seen_at": "2024-12-24T10:00:00Z",
    "last_seen_at": "2024-12-24T10:30:45Z",
    "occurred_at": "2024-12-24T10:30:45Z",
    "resolved": false,
    "request": {
      "url": "/users/123",
      "params": {"id": "123"},
      "user_agent": "Mozilla/5.0...",
      "ip_address": "192.168.1.1"
    },
    "user": {
      "id": 456
    },
    "backtrace": [
      "app/controllers/users_controller.rb:23:in `show'",
      "..."
    ],
    "metadata": {
      "error_hash": "abc123def456",
      "dashboard_url": "https://yourapp.com/red/errors/123"
    }
  }
}
```

### HTTP Headers

Webhooks include these headers:

```text
Content-Type: application/json
User-Agent: RailsErrorDashboard/1.0
X-Error-Dashboard-Event: error.created
X-Error-Dashboard-ID: 123
X-Error-Dashboard-Delivery: 3f2a9c0e7b1d4e6f8a0b2c4d6e8f0a1b
```

`X-Error-Dashboard-ID` is only on events about one error. `X-Error-Dashboard-Delivery` is the same on every retry
of a post, so a receiver can drop duplicates by it ([Delivery: at least once](/rails_error_dashboard/docs/reference/webhooks/#delivery-at-least-once)).

### Signing (HMAC-SHA256)

Anyone who learns a webhook URL can POST a fake "error" to it. Set a signing secret and every POST to `webhook_urls` carries two extra headers the receiver can verify:

```ruby
# config/initializers/rails_error_dashboard.rb
config.webhook_signing_secret = ENV["WEBHOOK_SIGNING_SECRET"]
# Generate one with: ruby -rsecurerandom -e 'puts SecureRandom.hex(32)'
```

```text
X-Error-Dashboard-Timestamp:     1760090400
X-Error-Dashboard-Signature-256: sha256=5d41402abc4b2a76b9719d911017c592...
```

The signature is `HMAC-SHA256(secret, "<timestamp>.<raw body>")`, hex-encoded. The timestamp (Unix seconds) is part of the signed string, so a captured request cannot be replayed later with a fresh timestamp. Without a secret the headers are absent and the webhook is sent exactly as before.

Every event RED posts to `webhook_urls` is signed the same way: `error.created`, `storm.detected`, `notifications.suppressed` and `baseline.anomaly_detected`. Slack, Discord, Telegram and PagerDuty posts are not signed; those services define their own payloads.

**Verifying in Ruby** (the gem ships the check, or copy the three lines inside it):

```ruby
# A Rails receiver
class ErrorHooksController < ApplicationController
  skip_before_action :verify_authenticity_token

  def create
    body = request.body.read
    valid = RailsErrorDashboard::Services::WebhookSigner.valid?(
      body,
      timestamp: request.headers["X-Error-Dashboard-Timestamp"],
      signature: request.headers["X-Error-Dashboard-Signature-256"],
      secret: ENV.fetch("WEBHOOK_SIGNING_SECRET"),
      tolerance: 300  # seconds; reject anything older
    )
    return head :unauthorized unless valid

    payload = JSON.parse(body)
    # ...
    head :ok
  end
end

# Without the gem on the receiving side:
expected = "sha256=" + OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{body}")
ActiveSupport::SecurityUtils.secure_compare(expected, signature) && (Time.now.to_i - timestamp.to_i).abs <= 300
```

**Verifying in Node.js:**

```js
const crypto = require("crypto");

function verify(rawBody, headers, secret, toleranceSeconds = 300) {
  const timestamp = headers["x-error-dashboard-timestamp"];
  const signature = headers["x-error-dashboard-signature-256"] || "";
  if (Math.abs(Date.now() / 1000 - Number(timestamp)) > toleranceSeconds) return false;
  const expected = "sha256=" + crypto.createHmac("sha256", secret).update(`${timestamp}.${rawBody}`).digest("hex");
  return expected.length === signature.length && crypto.timingSafeEqual(Buffer.from(expected), Buffer.from(signature));
}
```

Verify against the **raw** request body, before any JSON parsing or re-serialisation: a single reordered key or changed whitespace produces a different digest.

### Timeout

Webhook requests timeout after 10 seconds to prevent blocking.

---

## Complete Configuration Example

Here's a full configuration using all notification backends:

```ruby
# config/initializers/rails_error_dashboard.rb
RailsErrorDashboard.configure do |config|
  # Dashboard credentials come from the ERROR_DASHBOARD_USER and
  # ERROR_DASHBOARD_PASSWORD environment variables. Don't set them here.

  # Dashboard URL (for links in notifications)
  config.dashboard_base_url = ENV['DASHBOARD_BASE_URL'] || 'https://yourapp.com'

  # Email notifications (for all errors)
  config.enable_email_notifications = true
  config.notification_email_recipients = ENV.fetch('ERROR_NOTIFICATION_EMAILS', '').split(',')
  config.notification_email_from = 'errors@yourapp.com'

  # Slack notifications (for all errors)
  config.enable_slack_notifications = true
  config.slack_webhook_url = ENV['SLACK_WEBHOOK_URL']

  # Discord notifications (for all errors)
  config.enable_discord_notifications = true
  config.discord_webhook_url = ENV['DISCORD_WEBHOOK_URL']

  # Telegram notifications (for all errors)
  config.enable_telegram_notifications = true
  config.telegram_bot_token = ENV['TELEGRAM_BOT_TOKEN']
  config.telegram_chat_id = ENV['TELEGRAM_CHAT_ID']

  # PagerDuty notifications (CRITICAL ERRORS ONLY)
  config.enable_pagerduty_notifications = true
  config.pagerduty_integration_key = ENV['PAGERDUTY_INTEGRATION_KEY']

  # Custom webhooks (for all errors)
  config.enable_webhook_notifications = true
  config.webhook_urls = ENV.fetch('WEBHOOK_URLS', '').split(',')
end
```

### Environment Variables (.env)

```bash
# Dashboard
DASHBOARD_BASE_URL=https://yourapp.com
# Dashboard login: not needed in development and test. Everywhere else, set
# both. Generate the password with: openssl rand -base64 32
# ERROR_DASHBOARD_USER=admin
# ERROR_DASHBOARD_PASSWORD=

# Email
ERROR_NOTIFICATION_EMAILS=dev-team@example.com,alerts@example.com

# Slack
SLACK_WEBHOOK_URL=https://hooks.slack.com/services/YOUR/WEBHOOK/URL

# Discord
DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/YOUR/WEBHOOK/URL

# Telegram
TELEGRAM_BOT_TOKEN=123456789:AAF...
TELEGRAM_CHAT_ID=-1001234567890

# PagerDuty (critical errors only)
PAGERDUTY_INTEGRATION_KEY=your_pagerduty_integration_key

# Custom Webhooks
WEBHOOK_URLS=https://service1.com/webhook,https://service2.com/webhook
```

---

## Notification Strategy Recommendations

### For Small Teams (< 5 developers)

```ruby
config.enable_email_notifications = true
config.enable_slack_notifications = true
config.enable_discord_notifications = false
config.enable_pagerduty_notifications = false
config.enable_webhook_notifications = false
```

**Why**: Email + Slack provides good coverage without overwhelming the team.

### For Medium Teams (5-20 developers)

```ruby
config.enable_email_notifications = true
config.enable_slack_notifications = true
config.enable_discord_notifications = true  # If team uses Discord
config.enable_pagerduty_notifications = true  # For critical errors
config.enable_webhook_notifications = false
```

**Why**: Multiple channels + PagerDuty for critical alerts ensures on-call coverage.

### For Large Teams (20+ developers)

```ruby
config.enable_email_notifications = false  # Too noisy
config.enable_slack_notifications = true   # #errors channel
config.enable_discord_notifications = true  # Alternative channel
config.enable_pagerduty_notifications = true  # Critical alerts
config.enable_webhook_notifications = true  # Custom integrations
```

**Why**: Focus on actionable channels, skip email noise, use PagerDuty for escalation.

---

## Testing Notifications

To test your notification configuration:

```ruby
# rails console
error = begin
  raise StandardError, "Test error notification"
rescue => e
  e
end

RailsErrorDashboard::Commands::LogError.call(error, {
  controller_name: "TestController",
  action_name: "test_action",
  platform: "API"
})
```

Check that notifications arrive in:
- ✅ Email inbox
- ✅ Slack channel
- ✅ Discord channel
- ✅ PagerDuty incidents (only for critical errors)
- ✅ Webhook endpoints

---

## Disabling Notifications in Development

To avoid notification spam during development:

```ruby
# config/environments/development.rb
Rails.application.configure do
  # Disable all notifications in development
  config.after_initialize do
    if defined?(RailsErrorDashboard)
      RailsErrorDashboard.configuration.enable_email_notifications = false
      RailsErrorDashboard.configuration.enable_slack_notifications = false
      RailsErrorDashboard.configuration.enable_discord_notifications = false
      RailsErrorDashboard.configuration.enable_pagerduty_notifications = false
      RailsErrorDashboard.configuration.enable_webhook_notifications = false
    end
  end
end
```

---

## Troubleshooting

### Notifications not sending

1. **Check configuration**:
   ```ruby
   rails console
   config = RailsErrorDashboard.configuration
   config.enable_slack_notifications  # Should be true
   config.slack_webhook_url  # Should have URL
   ```

2. **Check background jobs**:
   ```ruby
   # Ensure ActiveJob is configured
   Rails.application.config.active_job.queue_adapter  # Should be :sidekiq or :solid_queue

   # Check job queue
   Sidekiq::Queue.new("default").size  # Should see jobs
   ```

3. **Check logs**:
   ```bash
   tail -f log/production.log | grep "notification"
   ```

### Webhook timeouts

If webhooks are timing out:

1. Increase timeout in job (default: 10s)
2. Check webhook endpoint is responding
3. Consider async webhook processing

### PagerDuty not triggering

PagerDuty only triggers for **critical** errors. Test with:

```ruby
error = begin
  raise SecurityError, "Test critical error"  # Critical type
rescue => e
  e
end

RailsErrorDashboard::Commands::LogError.call(error, {})
```

---

## Muting Notifications for Specific Errors

You can mute individual errors to suppress all notifications while still tracking them in the dashboard. This is useful for known issues, expected errors from scanners, or errors waiting on third-party fixes.

**Muted errors:**
- Still appear in the dashboard (with a bell-slash icon)
- Still get ingested, deduplicated, and counted
- Still fire plugin events (`:on_error_logged`, `:on_error_recurred`)
- Do **not** trigger any notifications (Slack, email, Discord, Telegram, PagerDuty, webhooks)
- Do **not** trigger baseline anomaly alerts

**How to mute:**
- Click the "Mute" button on the error detail page sidebar
- Optionally provide your name and a reason (reason is saved as a comment)
- For several errors, use a batch mute from a script or the console (the error list's toolbar has
  only Resolve and Delete); see [Batch Operations](/rails_error_dashboard/docs/guides/batch-operations/)

**How to unmute:**
- Click the "Unmute" button on the error detail page sidebar
- For several errors, use a batch unmute from a script or the console

**Mute vs Snooze:**

| | Mute | Snooze |
|---|---|---|
| **Purpose** | Suppress notifications | Hide from dashboard list |
| **Duration** | Permanent (until unmuted) | Time-limited (auto-expires) |
| **Notifications** | Silenced | Still fire |
| **Dashboard** | Visible (bell-slash icon) | Hidden when "Hide snoozed" filter is on |

---

## Next Steps

- Configure your preferred notification backends
- Test notifications work correctly
- Set up appropriate channels/webhooks
- Configure environment variables
- Monitor error notifications
- Use mute to silence known/expected errors

For more help, see the [main README](https://github.com/AnjanJ/rails_error_dashboard/blob/main/README.md).
