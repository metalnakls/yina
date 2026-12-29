# Managed defaults

`Preference.defaultPreference` overlays the bundled `DefaultPreferences.plist` on the built-in values before registration. Saved settings take precedence. This includes the [subtitle preset](unified-settings.md#subtitle-styles). A clean start skips the plist.

The current app retains `ManagedDefaults.json` for export and release validation. Startup and activation no longer apply or refresh that feed. Ship default changes in the app.

The debug build adds **Export Current Settings as Defaults…** to the app menu. Adjust the settings in the debug app, export `ManagedDefaults.json`, review it, then run:

```sh
other/publish_defaults.py /path/to/ManagedDefaults.json
```

That validates and updates the checked-in feed without publishing. The legacy `--publish` option pushes the JSON separately and requires explicit approval. It can still affect older clients.

The export excludes update-channel selection, device-specific audio and hardware choices, languages, volume levels, window geometry, custom control-bar layout, screenshot choices and the Live Text privacy setting.
