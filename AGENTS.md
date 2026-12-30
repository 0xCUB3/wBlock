# wBlock issue and PR replies

For documentation-only changes, briefly say what changed. Skip release numbers and release timing.

When an app fix is merged but unreleased, name the first public wBlock release expected to include it. Say “This fix is scheduled for wBlock 4.0.2” instead of “in the next build” or “in the next release.” The version here is an example. Merging a fix does not make it available to users.

Before posting about an app fix, check the release target against the latest public release. Use the planned release version if specified, otherwise check `MARKETING_VERSION` in `wBlock.xcodeproj/project.pbxproj`. If the target is unclear or still matches the published version, confirm it with the maintainer before promising a version. For a shipped fix, name the release that included it.

# Release announcements

Use concise bullet points for TestFlight release notes and Discord release announcements.

# AI disclosure

For any AI-assisted pull request, issue, or comment on this repository, end the text with a footer naming the exact model that generated it (for example, `Generated with <model name>`). Automated coding agents contributing to this repo must include that footer in every PR description, issue, and commit message they write.
