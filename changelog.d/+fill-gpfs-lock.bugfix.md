`run-fill` has `eb-stack` take a record lock on a plan directory on GPFS. A `flock` can stay on its own node there, so two node agents could change the state of one plan at once.
