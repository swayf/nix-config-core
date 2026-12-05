# Pinned bb-app package (bb Server + host-daemon), built without auto-update.
{
  lib,
  buildNpmPackage,
  fetchurl,
  makeWrapper,
  nodejs_24,
}:

buildNpmPackage (finalAttrs: {
  pname = "bb-app";
  version = "0.51.0";
  nodejs = nodejs_24;

  src = fetchurl {
    url = "https://registry.npmjs.org/bb-app/-/bb-app-${finalAttrs.version}.tgz";
    hash = "sha256-mhZUATLyqAZUyg22u8Ger12aYnOXUyw/2eeHPwSM7ZQ=";
  };
  npmDepsHash = "sha256-TZCegstpLAsfpl9chktc146uGUM1DstLvE7Y04PQaUM=";
  sourceRoot = "package";

  # The release contains compiled entry points, but no npm lockfile. Its
  # devDependencies refer to an unpublished monorepo workspace.
  postPatch = ''
    sed -i '/^  "devDependencies": {$/,/^  },$/d' package.json
    cp ${./package-lock.json} package-lock.json
  '';
  dontNpmBuild = true;
  env.npm_config_build_from_source = "true";
  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall
    package="$out/lib/bb-app"
    mkdir -p "$out/bin" "$package"
    cp -R app dist host-daemon server node_modules package.json LICENSE "$package/"
    for bin in bb-server bb-host-daemon bb; do
      makeWrapper ${nodejs_24}/bin/node "$out/bin/$bin" \
        --add-flags "$package/dist/$bin.js"
    done
    runHook postInstall
  '';

  meta = {
    description = "bb Server and execution machine daemon";
    homepage = "https://github.com/get-bb/bb";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
  };
})
