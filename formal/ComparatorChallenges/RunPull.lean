import ComparatorChallenges.RunPullModel

theorem pull_without_shard_plan_is_refused (mixedRoles : Bool) :
    pullDecision true false mixedRoles = Decision.refused := by
  decide +revert

theorem cpu_prerequisites_are_refused :
    pullDecision true true true = Decision.refused := by
  decide +revert

theorem one_kind_of_node_is_pulled :
    pullDecision true true false = Decision.agent := by
  decide +revert

theorem without_pull_units_stay (shardPlan mixedRoles : Bool) :
    pullDecision false shardPlan mixedRoles = Decision.units := by
  decide +revert

theorem reported_line_is_finalized (agentOk : Bool) :
    unreportedPull true agentOk = LineStatus.finalized := by
  decide +revert

theorem unreported_line_of_a_clean_agent_is_elsewhere :
    unreportedPull false true = LineStatus.elsewhere := by
  decide +revert

theorem unreported_line_of_a_failed_agent_names_the_agent :
    unreportedPull false false = LineStatus.agentFailed := by
  decide +revert

theorem given_cores_are_kept :
    allocationCores (some 6) (some 12) 4 = 6 := by
  decide +revert

theorem slurm_cores_fill_absent_cores :
    allocationCores none (some 12) 4 = 12 ∧ allocationCores none (some 0) 4 = 4 := by
  decide +revert

theorem slurm_memory_fills_absent_memory :
    allocationMem none (some 2048) = some 2048 ∧ allocationMem none (some 0) = none := by
  decide +revert

theorem given_memory_is_kept :
    allocationMem (some 900) (some 2048) = some 900 := by
  decide +revert

theorem absent_cores_are_at_least_one :
    allocationCores none none 0 = 1 ∧ allocationCores none (some 0) 0 = 1 := by
  decide +revert

theorem absent_cores_fit_u32 :
    allocationCores none none coreLimit = coreLimit
      ∧ allocationCores none none (coreLimit + 1) = coreLimit
      ∧ allocationCores none (some 0) (coreLimit + 1) = coreLimit := by
  decide +revert

theorem given_zero_memory_is_kept :
    allocationMem (some 0) (some 2048) = some 0 := by
  decide +revert

theorem rewritten_run_id_is_refused :
    workerName idPlus = idUnder
      ∧ workerName idColon = idUnder
      ∧ workerName idAt = idUnder
      ∧ workerName idUnder = idUnder
      ∧ workerName (List.replicate 65 'a') = List.replicate 64 'a'
      ∧ workerName "run/7-cpu".toList = "run_7-cpu".toList
      ∧ workerName "/x".toList = "n_x".toList
      ∧ workerName (List.replicate 64 'a') = List.replicate 64 'a'
      ∧ workerName idPlus != idPlus
      ∧ pullWorker true idPlus = Decision.refused
      ∧ pullWorker true idColon = Decision.refused
      ∧ pullWorker true idAt = Decision.refused
      ∧ pullWorker true (List.replicate 65 'a') = Decision.refused
      ∧ pullWorker true idUnder = Decision.agent
      ∧ pullWorker true (List.replicate 64 'a') = Decision.agent
      ∧ pullWorker false idPlus = Decision.agent := by
  decide +revert

theorem pulled_footprint_is_the_sum :
    admittedFootprint (pullFootprints [some 111, some 222]) (some 10) = 333
      ∧ admittedFootprint (pullFootprints [some 111, none]) (some 10) = 121
      ∧ admittedFootprint (pullFootprints [none, none]) (some 10) = 20
      ∧ admittedFootprint { footprint := none, missing := 0 } (some 10) = 10
      ∧ admittedFootprint { footprint := none, missing := 0 } none = 0
      ∧ admittedFootprint (pullFootprints [some u64Max, some 1]) (some 10) = u64Max
      ∧ admittedFootprint (pullFootprints [some 1, some 2]) (some 10) = 3
      ∧ admittedFootprint (pullFootprints [some 2, some 3]) (some 10) = 5 := by
  decide +revert

theorem full_affinity_mask_is_counted :
    affinityCores (some fullMask) = 1024
      ∧ affinityCores (some almostMask) = 1023
      ∧ affinityCores none = 1
      ∧ maskCores [[true, true]] = 2
      ∧ maskCores [[true]] = 1
      ∧ maskCores [[false]] = 0
      ∧ maskCores [[]] = 0 := by
  decide +revert
