`exec staged-prepare` is eb-staged-rebuild's preparation program when a site
sets `[licences.gids]` and no `[rebuild] prepare`: a licensed line's staged
tree and module file get its group and lose others' access before the swap,
walked by directory descriptor without following a link.
