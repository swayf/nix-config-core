# Proxy fragment for an isolated Mihomo instance. Route to `fixed` or
# `via-relay` in the caller's rules, after rejecting IPv6. Both runtime files
# contain plain (unchained) proxies; never pass their contents to Nix.
{ exit, relay }:
let
  provider = endpoint: {
    type = "file";
    path = endpoint.providerFile;
  };
  group = name: source: endpoint: {
    inherit name;
    type = "select";
    use = [ source ];
    filter = "^${endpoint.nodeName}$";
    empty-fallback = "REJECT";
  };
in
assert builtins.all (endpoint:
  builtins.isString endpoint.providerFile && endpoint.providerFile != ""
  && builtins.match "[A-Za-z0-9_-]+" endpoint.nodeName != null
) [ exit relay ];
assert exit.providerFile != relay.providerFile;
{
  proxy-providers = {
    exit = provider exit;
    relay = provider relay;
    # Apply the dialer only to this view of the same exit file.
    via-relay = provider exit // { override.dialer-proxy = "relay"; };
  };
  proxy-groups = [
    (group "fixed" "exit" exit)
    (group "relay" "relay" relay)
    (group "via-relay" "via-relay" exit)
  ];
}
