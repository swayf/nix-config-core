# Proxy fragment for an isolated Mihomo instance. Route to one of the generated
# `via-<relay>` groups or `fixed` in the caller's rules, after rejecting IPv6.
# All runtime files contain plain (unchained) proxies; never pass their contents to Nix.
{ exit, relays }:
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
  reserved = [ "exit" "fixed" "egress" "REJECT" "DIRECT" "PROXY" "AUTO" ];
  validEndpoint = endpoint:
    builtins.isString (endpoint.providerFile or null) && endpoint.providerFile != ""
    && builtins.isString (endpoint.nodeName or null)
    && builtins.match "[A-Za-z0-9_-]+" endpoint.nodeName != null;
  validRelay = relay:
    validEndpoint relay
    && builtins.isString (relay.name or null)
    && builtins.match "[a-z][a-z0-9-]*" relay.name != null
    && !(builtins.elem relay.name reserved);
  unique = list:
    builtins.length list == builtins.length (
      builtins.attrNames (builtins.listToAttrs (map (x: { name = x; value = null; }) list))
    );
  relayNames = map (relay: relay.name) relays;
  providerFiles = [ exit.providerFile ] ++ map (relay: relay.providerFile) relays;
  viaName = relay: "via-${relay.name}";
in
assert validEndpoint exit;
assert builtins.isList relays && builtins.all validRelay relays;
assert unique relayNames;
assert unique providerFiles;
{
  proxy-providers =
    { exit = provider exit; }
    // builtins.listToAttrs (builtins.concatMap (relay: [
      { name = relay.name; value = provider relay; }
      # Apply the dialer only to this view of the same exit file.
      { name = viaName relay; value = provider exit // { override.dialer-proxy = relay.name; }; }
    ]) relays);
  proxy-groups =
    [ (group "fixed" "exit" exit) ]
    ++ builtins.concatMap (relay: [
      (group relay.name relay.name relay)
      (group (viaName relay) (viaName relay) exit)
    ]) relays;
}
