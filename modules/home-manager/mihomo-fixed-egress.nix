# Proxy fragment for one isolated Mihomo. Named exits share relay groups and
# prefix their own `via-<relay>` and `fixed` groups with `<name>-`. The original
# single `exit` form uses no prefix. Never pass runtime file contents to Nix.
{ exit ? null, exits ? { }, relays }:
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
  validName = name: builtins.isString name && builtins.match "[a-z][a-z0-9-]*" name != null;
  validRelay = relay:
    validEndpoint relay && validName (relay.name or null) && !(builtins.elem relay.name reserved);
  unique = list:
    builtins.length list == builtins.length (
      builtins.attrNames (builtins.listToAttrs (map (x: { name = x; value = null; }) list))
    );
  endpoints = if exit != null then { "" = exit; } else exits;
  perExit = builtins.concatMap (name:
    let
      endpoint = endpoints.${name};
      prefix = if name == "" then "" else "${name}-";
      source = "${prefix}exit";
      via = relay: "${prefix}via-${relay.name}";
    in [ {
      name = source;
      value = provider endpoint;
      proxyGroup = group "${prefix}fixed" source endpoint;
    } ] ++ map (relay: {
      name = via relay;
      # Apply the dialer only to this view of the same exit file.
      value = provider endpoint // { override.dialer-proxy = relay.name; };
      proxyGroup = group (via relay) (via relay) endpoint;
    }) relays
  ) (builtins.attrNames endpoints);
  entries = map (relay: {
    inherit (relay) name;
    value = provider relay;
    proxyGroup = group relay.name relay.name relay;
  }) relays ++ perExit;
in
assert (exit != null) != (exits != { });
assert builtins.all validName (builtins.attrNames exits);
assert builtins.all validEndpoint (builtins.attrValues endpoints);
assert builtins.isList relays && builtins.all validRelay relays;
assert unique (map (e: e.providerFile) (builtins.attrValues endpoints ++ relays));
assert unique (map (e: e.name) entries);
assert unique (map (e: e.proxyGroup.name) entries);
{
  proxy-providers = builtins.listToAttrs entries;
  proxy-groups = map (e: e.proxyGroup) entries;
}
