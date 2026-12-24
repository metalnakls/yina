# yina

Work from the checkout root. The maintained branch is `meh`, with app sources in `yina/`. Use `git worktree list` for linked checkouts. Keep the nested `plugin-opensub/` history separate. Preserve the Sketch original, traces and recovery bundles as local assets.

Use [queue.md](queue.md) for project tasks and ideas. Keep entries short and public-safe. Update them at milestones. Use Evenator when available for scoped local commits and queue entries. A plan grants no permission to act. Push only with explicit approval.

## Player changes

Use the [native UI guide](docs/native-ui-guide.md#where-to-make-a-change) to find the state owner, renderer and focused check. Trace the input through the current code and update the guide alongside contract changes. Keep one implementation for equivalent controls and cards. Playback state belongs in the existing playback button and its rendered regression. For a substantive UI change, use the affected playback state as the focused visual check. Skip checks for obvious low-risk edits.

Show the current media filename in the player title bar. Give authorized preview files and windows the feature name, display it in the window and extend content into a transparent thick unified title bar. Use native translucent menus.

Use the requested app’s native MCP, including the specific MCP named by the user. If unavailable or incapable, explain the exact alternative and get approval before switching. Preserve focus, window placement, selection and zoom.

## Local install

Skip builds and installs for documentation and routine low-risk edits. For an authorized local installation use [other/build_install.sh](other/build_install.sh). Run it without arguments to reuse the checkout’s `build/` directory for DerivedData. The installer excludes it from Time Machine before building. An optional first argument selects an isolated directory already excluded from Time Machine. Preserve pinned `SourcePackages/` and prepared `deps/` for offline builds. Local installs and publication both use Release. The app has one update channel.

Use elevated Keychain access and the installer’s `DEFAULT_SIGN_IDENTITY`. Stop on ambiguity. An override through `IINA_CODESIGN_IDENTITY` needs explicit permission. Consult `app-build-install-scripts` and `macos-app-signing` for installer failures or build, CI and signing changes. Verify the signed installation at `/Applications/yina.app`. Keep the rotating backup at `.build-backups/yina.app`.

Preview cleanup with [other/clean_local_build_artifacts.sh](other/clean_local_build_artifacts.sh). Use `--apply` only for requested removal matching the preview. Preserve the installed app, backup, worktrees, sources and locked packages.

## Versions and publication

[Deployment.xcconfig](Configs/Deployment.xcconfig) uses `VERSION` via `YINA_VERSION` for Sparkle comparison. Local installs append a UTC timestamp only to `MARKETING_VERSION`. Published builds use the release number in both fields. Change [VERSION](VERSION) only on explicit request, in the release commit. Preserve upstream history and provenance. Sparkle releases must increase.

For a routine release on `meh`, obtain explicit approval for both push and publication. Push the reviewed commit to `yina/meh` and run [other/release.sh](other/release.sh) once from that commit. It verifies the ad-hoc signed Release app, runs playback checks, signs and verifies `yina.zip` with Sparkle, then tags and publishes the release and deploys the page and feeds through `gh-pages`. Verify the published download matches the signed archive. Separately check that the live `appcast.xml` and `appcast-beta.xml` advertise that version and archive.

Use `other/release.sh --dry-run` only for a requested rehearsal, release tooling changes or a specific risk the normal checks would miss. It repeats the build, tests, packaging and signing. Publication recreates the archive.

Keep `SUFeedURL` and `SUPublicEDKey` in [Info.plist](yina/Info.plist) tied to yina. Preserve the legacy `yina/dsa_pub.pem` fallback and keep private keys in Keychain or CI secrets.
