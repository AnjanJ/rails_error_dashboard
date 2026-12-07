---
layout: default
title: "Rails Error Dashboard Documentation"
order: 1
---

# Rails Error Dashboard Documentation

Welcome to the Rails Error Dashboard documentation! This guide will help you get started, customize your setup, and make the most of the advanced features.

## Documentation Structure

### Getting Started
- **[Quickstart Guide](/rails_error_dashboard/docs/quickstart/)** - Get up and running in 5 minutes
- **[Installation](https://github.com/AnjanJ/rails_error_dashboard/blob/main/README.md#quick-start)** - Detailed installation instructions
- **[Configuration](/rails_error_dashboard/docs/guides/configuration/)** - Complete configuration reference
- **[Upgrading](/rails_error_dashboard/docs/upgrading/)** - The upgrade, and the releases that need a step
- **[Running in Production](/rails_error_dashboard/docs/production/)** - What RED needs from your app before the first deploy
- **[Uninstall Guide](/rails_error_dashboard/docs/reference/uninstall/)** - Complete removal instructions (manual + automated)
- **[FAQ](/rails_error_dashboard/docs/reference/faq/)** - Common questions answered

### Core Features
- **[Error Tracking & Capture](/rails_error_dashboard/docs/features/#error-tracking--capture)** - Understanding the main dashboard
- **[Workflow Management](/rails_error_dashboard/docs/features/#resolution-workflow)** - Managing and resolving errors
- **[Notifications](/rails_error_dashboard/docs/guides/notifications/)** - Setting up alerts (Slack, Email, Discord, PagerDuty)

### Monitoring & Health (v0.3)
- **[System Health Snapshots](/rails_error_dashboard/docs/features/#system-health-snapshot-new)** - GC stats, threads, connection pool, memory, RubyVM cache, YJIT stats
- **[N+1 Query Detection](/rails_error_dashboard/docs/features/#n1-query-detection)** - Detect N+1 queries from breadcrumbs
- **[Job Health](/rails_error_dashboard/docs/features/#job-health-page)** - Job-queue stats captured at error time (Sidekiq, SolidQueue, GoodJob), aggregated across errors — not a live queue view
- **[Database Health](/rails_error_dashboard/docs/features/#database-health-page)** - PgHero-style live table and index stats (PostgreSQL-only) plus connection-pool state at error time
- **[Cache Health](/rails_error_dashboard/docs/features/#cache-health-analysis)** - Cache hit rates and miss patterns
- **[Deprecation Tracking](/rails_error_dashboard/docs/features/#deprecation-warnings)** - Track Rails deprecation warnings (the host's deprecation behaviour must include `:notify`)
- **[Missing Translation Tracking](/rails_error_dashboard/docs/features/#missing-translation-tracking)** - Every I18n key your app looked up and did not have, by locale, with the call site (opt-in; wraps `I18n.exception_handler`)

### Deep Debugging (v0.4)
- **[Local Variable Capture](/rails_error_dashboard/docs/features/#local-variable-capture-v040)** - Capture local variables at the point of exception via TracePoint
- **[Instance Variable Capture](/rails_error_dashboard/docs/features/#instance-variable-capture-v040)** - Capture instance variables from the raising object
- **[Swallowed Exception Detection](/rails_error_dashboard/docs/features/#swallowed-exception-detection-v040)** - Detect silently rescued exceptions (Ruby 3.3+)
- **[On-Demand Diagnostic Dump](/rails_error_dashboard/docs/features/#on-demand-diagnostic-dump-v040)** - Snapshot system state on demand
- **[Rack Attack Event Tracking](/rails_error_dashboard/docs/features/#rack-attack-event-tracking-v040)** - Track throttle/blocklist events as breadcrumbs
- **[Process Crash Capture](/rails_error_dashboard/docs/features/#process-crash-capture-v040)** - Capture crashes via at_exit hook

### Advanced Analytics
- **[Source Code Integration](/rails_error_dashboard/docs/features/source-code-integration/)** - View source code, git blame, and repository links in errors
- **[Advanced Error Grouping](/rails_error_dashboard/docs/features/advanced-error-grouping/)** - Fuzzy matching, co-occurring errors, cascades
- **[Baseline Monitoring](/rails_error_dashboard/docs/features/baseline-monitoring/)** - Statistical anomaly detection and alerts
- **[Platform Comparison](/rails_error_dashboard/docs/features/platform-comparison/)** - iOS vs Android vs API health analysis
- **[Occurrence Patterns](/rails_error_dashboard/docs/features/occurrence-patterns/)** - Cyclical patterns and burst detection
- **[Error Correlation](/rails_error_dashboard/docs/features/error-correlation/)** - Release and user correlation analysis

### Customization
- **[Multi-App Support](/rails_error_dashboard/docs/features/multi-app-performance/)** - Track multiple applications from one dashboard
- **[Customization Guide](/rails_error_dashboard/docs/guides/customization/)** - Customize views, severity rules, and behavior
- **[Settings Dashboard](/rails_error_dashboard/docs/guides/settings/)** - View current configuration and verify feature status
- **[Plugin System](/rails_error_dashboard/docs/features/plugin-system/)** - Build custom plugins and integrations
- **[Database Options](/rails_error_dashboard/docs/guides/database-options/)** - Using a separate database

### Integration
- **[Mobile App Integration](/rails_error_dashboard/docs/guides/mobile-app-integration/)** - Log mobile-originated errors through your own API endpoint
- **[Batch Operations](/rails_error_dashboard/docs/guides/batch-operations/)** - Bulk error management
- **[API Reference](/rails_error_dashboard/docs/reference/api-reference/)** - The dashboard's HTTP routes and the Ruby API
- **[Real-Time Updates](/rails_error_dashboard/docs/guides/real-time-updates/)** - Opt-in Turbo Streams live updates (`enable_live_updates`; requires `turbo-rails` + ActionCable in the host)
- **[Solid Queue Setup](/rails_error_dashboard/docs/guides/solid-queue-setup/)** - Configure Solid Queue for async logging

### Performance & Optimization
- **[Database Optimization](/rails_error_dashboard/docs/guides/database-optimization/)** - Query performance and indexing
- **[Backtrace Limiting](/rails_error_dashboard/docs/guides/backtrace-limiting/)** - Reduce storage size
- **[Error Sampling & Filtering](/rails_error_dashboard/docs/guides/error-sampling-and-filtering/)** - High-volume error handling
- **[Error Trend Visualizations](/rails_error_dashboard/docs/guides/error-trend-visualizations/)** - Analytics and charting

### Development
- **[Changelog](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md)** - Version history and updates
- **[Migration Strategy](/rails_error_dashboard/docs/reference/migration-strategy/)** - How RED's migrations are built (for contributors)
- **[Testing](/rails_error_dashboard/docs/reference/testing/)** - Running and writing tests
- **[Troubleshooting](/rails_error_dashboard/docs/reference/troubleshooting/)** - Common problems and solutions
- **[Security Policy](https://github.com/AnjanJ/rails_error_dashboard/blob/main/SECURITY.md)** - Report vulnerabilities and security best practices

## Quick Links

### For New Users
1. [Quickstart Guide](/rails_error_dashboard/docs/quickstart/) - 5-minute setup
2. [Configuration](/rails_error_dashboard/docs/guides/configuration/) - Basic configuration
3. [Notifications](/rails_error_dashboard/docs/guides/notifications/) - Set up Slack alerts

### For Advanced Users
1. [Local Variable Capture](/rails_error_dashboard/docs/features/#local-variable-capture-v040) - Debug with exact variable values
2. [Swallowed Exception Detection](/rails_error_dashboard/docs/features/#swallowed-exception-detection-v040) - Find silently rescued exceptions
3. [Diagnostic Dumps](/rails_error_dashboard/docs/features/#on-demand-diagnostic-dump-v040) - Snapshot system state on demand
4. [Plugin System](/rails_error_dashboard/docs/features/plugin-system/) - Custom integrations

### For Developers
1. [API Reference](/rails_error_dashboard/docs/reference/api-reference/) - The dashboard's HTTP routes and the Ruby API
2. [Plugin Development](/rails_error_dashboard/docs/features/plugin-system/#1-create-a-plugin) - Build plugins
3. [Testing Guide](/rails_error_dashboard/docs/reference/testing/) - Test your setup

## Documentation by Use Case

### "I want to get started quickly"
→ [Quickstart Guide](/rails_error_dashboard/docs/quickstart/)

### "I need to customize error severity levels"
→ [Customization Guide](/rails_error_dashboard/docs/guides/customization/#custom-severity-rules)

### "I want Slack notifications for critical errors"
→ [Notifications Guide](/rails_error_dashboard/docs/guides/notifications/#slack-notifications)

### "I need to track errors by app version"
→ [Error Correlation](/rails_error_dashboard/docs/features/error-correlation/#release-correlation)

### "I want to build a custom integration"
→ [Plugin System Guide](/rails_error_dashboard/docs/features/plugin-system/)

### "I need to understand platform stability"
→ [Platform Comparison](/rails_error_dashboard/docs/features/platform-comparison/)

### "I want proactive alerting for anomalies"
→ [Baseline Monitoring](/rails_error_dashboard/docs/features/baseline-monitoring/)

### "I want to see exact variable values when an exception occurs"
→ [Local Variable Capture](/rails_error_dashboard/docs/features/#local-variable-capture-v040) (enable `enable_local_variables` and/or `enable_instance_variables`)

### "I want to find exceptions that are silently rescued"
→ [Swallowed Exception Detection](/rails_error_dashboard/docs/features/#swallowed-exception-detection-v040) (requires Ruby 3.3+)

### "I want to snapshot my app's system state on demand"
→ [On-Demand Diagnostic Dump](/rails_error_dashboard/docs/features/#on-demand-diagnostic-dump-v040) (dashboard button or rake task)

### "I want to capture errors from process crashes"
→ [Process Crash Capture](/rails_error_dashboard/docs/features/#process-crash-capture-v040) (at_exit hook writes to disk, imported on next boot)

### "I want to see source code directly in error details"
→ [Source Code Integration](/rails_error_dashboard/docs/features/source-code-integration/)

### "I want to find N+1 queries or cache issues across all errors"
→ [Breadcrumbs](/rails_error_dashboard/docs/features/#breadcrumbs--request-activity-trail-new) (enable breadcrumbs, then visit N+1 Queries or Cache Health pages)

### "I need to track multiple Rails applications"
→ [Multi-App Support](/rails_error_dashboard/docs/features/multi-app-performance/)

### "I'm deploying to production"
→ [Running in Production](/rails_error_dashboard/docs/production/)

### "I need to upgrade Rails Error Dashboard"
→ [Upgrading](/rails_error_dashboard/docs/upgrading/)

### "I need to uninstall Rails Error Dashboard"
→ [Uninstall Guide](/rails_error_dashboard/docs/reference/uninstall/)

## Searching the Documentation

- **Configuration options**: See [Configuration Guide](/rails_error_dashboard/docs/guides/configuration/)
- **Ruby API and HTTP routes**: See [API Reference](/rails_error_dashboard/docs/reference/api-reference/)
- **Term definitions**: See [Glossary](/rails_error_dashboard/docs/reference/glossary/)
- **Code examples**: Most guides include code examples
- **Troubleshooting**: Each guide has a troubleshooting section

## Getting Help

- **Issues**: [GitHub Issues](https://github.com/AnjanJ/rails_error_dashboard/issues)
- **Discussions**: [GitHub Discussions](https://github.com/AnjanJ/rails_error_dashboard/discussions)
- **Security**: [Security Policy](https://github.com/AnjanJ/rails_error_dashboard/blob/main/SECURITY.md) - Report security vulnerabilities
- **Stack Overflow**: Tag your questions with `rails-error-dashboard`

## Documentation Versions

This documentation follows the `main` branch. For what changed in each release, see the [Changelog](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md); before upgrading, see [Upgrading](/rails_error_dashboard/docs/upgrading/).

---

**Need help?** Check the guides above or [open an issue](https://github.com/AnjanJ/rails_error_dashboard/issues).
