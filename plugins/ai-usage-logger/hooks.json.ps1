{
  "hooks": {
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File \"$PLUGIN_ROOT/adapters/codex/codex_stop_hook.ps1\"",
            "timeout": 30,
            "statusMessage": "Logging AI usage"
          }
        ]
      }
    ]
  }
}
