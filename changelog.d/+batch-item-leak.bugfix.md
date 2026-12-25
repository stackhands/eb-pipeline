A rejected batch item releases its `argv` list and its `env` map.
Before this change, `parseItem` leaked both when it refused an item after reading part of it.
