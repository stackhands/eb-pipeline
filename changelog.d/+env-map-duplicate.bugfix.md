`EnvMap.put` releases the spare key copy and the value a duplicate key replaces.
Before this change, a repeated key left both copies allocated.
