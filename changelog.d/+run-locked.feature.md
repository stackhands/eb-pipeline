`eb-pipeline run --locked PLAN` runs only the plan saved in `PLAN`, the document that `run --plan-out` writes.
The run exits 78 and starts nothing when the computed plan or a saved input record differs.
That refusal writes no result file, no metrics file and no summary.
