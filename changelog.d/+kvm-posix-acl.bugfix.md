The virtiofs shares of `exec kvm` carry POSIX ACLs (`--posix-acl`), so a staged rebuild in the guest can read and keep the access metadata of the tree it publishes into.
