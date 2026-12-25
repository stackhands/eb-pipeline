`check --stack-checks` combines check statuses in the run-summary order.
The order is 130, then 143, then 2, then 1, then 78, then the first other status, then 75.
A status outside that list keeps the first such status, ahead of 75.
A Zig test measures that order with a separate rank table.
