# Options for the machine's own resolver.
#
# They live in a file of their own because a NixOS module may not mix an explicit `options`
# attribute with configuration written directly at the top level - and modules/services.nix, where
# Unbound is actually configured, is written entirely in that shorthand form.
{ lib, ... }:

{
  options.networking.hyperlocalDns = {
    extraInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.79.0.1" ];
      description = ''
        Addresses, in addition to the loopback ones Unbound already listens on, that it should answer
        queries on. Unbound binds these with ip-freebind (the nixpkgs module sets it by default), so
        the interface carrying them may appear later: a container that is not running yet cannot stop
        the resolver from starting.
      '';
    };

    extraAccessControl = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.79.0.2/32 allow" ];
      description = ''
        access-control entries added to Unbound's loopback defaults. Every extra interface needs one,
        since Unbound refuses clients it was not told about.
      '';
    };
  };
}
