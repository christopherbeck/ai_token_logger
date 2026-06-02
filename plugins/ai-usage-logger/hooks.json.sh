{
  "hooks": {
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "\"$PLUGIN_ROOT/adapters/codex/codex_stop_hook.sh\"",
            "timeout": 30,
            "statusMessage": "Logging AI usage"
          }
        ]
      }
    ]
  }
}
