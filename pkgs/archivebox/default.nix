# ArchiveBox, built by Nix from hash-pinned PyPI distributions.
#
# nixpkgs removed `archivebox` on 2025-08-01 and the alias left behind states the reason
# (pkgs/top-level/aliases.nix: "removed, since the packaged version was stuck on django 3"). Its
# successor cannot simply be re-added either: 0.9.x wants django >= 6.1, twisted >= 26.10,
# uvicorn >= 0.54 and psutil != 7.2.2 - none of which match the python set of the pinned nixpkgs -
# plus four distributions of its own (abxbus, abxpkg, abx-dl, abx-plugins) that nixpkgs does not
# carry at all. Rebuilding that tree by hand means carrying ~108 packages and every version bump in
# them; upstream's own dependency resolution is what actually knows how these versions fit together.
#
# So this installs ArchiveBox the way pip/uv users do, with Nix doing the fetching:
#
#   * manifest.nix lists one entry per distribution file - name, version, filename, url, SRI hash -
#     generated from a resolved lock by scripts/archivebox-lock.py. Nothing is downloaded that is
#     not in this list and nothing in it can change without a commit.
#   * every file is fetched with fetchurl (so it enters the store under its own hash) and handed to
#     `uv pip install --offline --no-index`, which installs exactly those versions into a venv: no
#     index access, no resolver decisions at build time, no network beyond the pinned fetches.
#   * all but one file are wheels for this exact interpreter and platform; atomicwrites ships only
#     an sdist, so uv builds it against the venv itself (--no-build-isolation) instead of an
#     isolated environment, which is what keeps even that step offline.
#
# Extending it is one command and one commit: scripts/archivebox-lock.py add <spec> <path> writes
# another manifest next to this one and services.archivebox.extraManifests points at it - the way
# an overlay extends a package set, but for a python tree that nixpkgs does not carry.
{ lib
, stdenvNoCC
, fetchurl
, linkFarmFromDrvs
, python3
, uv
, writeText
, extraManifests ? [ ]   # generated manifests to install alongside the base one
}:

let
  inherit (lib) concatLists foldl removeAttrs;

  manifest = import ./manifest.nix;

  # Extra manifests may repeat files of the base lock (a plugin that needs a newer build of
  # something already present), so later entries win - but two different hashes for one filename is
  # a contradiction between two locks, not an override, and has to stop the build.
  # A manifest is either the generated attrset ({ interpreter, files; }) or, for hand-written
  # extras, a bare list of file entries.
  toFiles = m: if m ? files then m.files else m;

  collected =
    let
      step = acc: f:
        let previous = acc.${f.filename} or null; in
        if previous != null && previous.hash != f.hash then
          throw ''
            The archivebox manifests disagree about ${f.filename}: one pins ${previous.hash}, another
            ${f.hash}. Regenerate the manifests together with scripts/archivebox-lock.py so two
            environments cannot diverge silently.''
        else
          acc // { ${f.filename} = f; };
    in
    foldl step { } (concatLists (map toFiles ([ manifest ] ++ map import extraManifests)));

  # Fetching each file by URL is what turns the manifest into store paths; `hash` is in SRI form, so
  # fetchurl verifies it exactly as PyPI published it.
  files =
    map (name: collected.${name} // { src = fetchurl (removeAttrs collected.${name} [ "pname" "version" "filename" "kind" ]); })
      (builtins.attrNames collected);

  # cpXY wheels are bound to one CPython minor version; the manifest records which one it was
  # resolved for so a nixpkgs python bump fails here instead of installing wrong-ABI binaries.
  interpreterMismatch = manifest.interpreter != python3.pythonVersion;

in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "archivebox";

  version = (lib.findFirst (f: f.pname == "archivebox") (throw "manifest.nix does not contain archivebox itself") files).version;

  dontUnpack = true;
  # A venv is created at its final path and never relocated, so the usual fixups would only touch
  # files that are already correct - and stripping would delete nothing but .pyc files uv does not
  # even write.
  dontFixup = true;

  nativeBuildInputs = [ uv ];

  # Every distribution file, by its real filename, in one read-only directory: that is what a
  # --find-links argument wants.
  dist = linkFarmFromDrvs "archivebox-dist" (map (f: f.src) files);

  # The full closure, pinned to the versions the lock resolved. Passed with --no-deps below so uv
  # installs exactly this set rather than resolving anything again.
  requirements = writeText "archivebox-requirements.txt" (
    lib.concatMapStringsSep "\n" (f: "${f.pname}==${f.version}") files
  );

  env.HOME = "\${TMPDIR}";          # uv wants a writable HOME and XDG dir; keep both out of the store
  env.XDG_CACHE_HOME = "\${TMPDIR}/xdg-cache";

  buildPhase = ''
    runHook preBuild

    export UV_LINK_MODE=copy UV_OFFLINE=1 UV_NO_CACHE=1

    uv venv --python ${python3}/bin/${python3.executable} "$out"

    # The one sdist in the lock is built against this environment rather than an isolated one, so
    # its build backend has to be installed first; everything it needs is already in dist/.
    uv pip install --offline --no-index --find-links "${finalAttrs.dist}" \
      --python "$out/bin/python" setuptools

    uv pip install --offline --no-index --find-links "${finalAttrs.dist}" \
      --no-build-isolation --python "$out/bin/python" -r "${finalAttrs.requirements}"

    runHook postBuild
  '';

  # Cheap and decisive: the entry points exist and the modules ArchiveBox' own startup imports can
  # be imported. Anything deeper (a database, a browser) belongs to the service, not to this build.
  doCheck = true;
  checkPhase = ''
    runHook preCheck

    test -x "$out/bin/archivebox"
    "$out/bin/python" -c 'import archivebox, django, abxpkg, abxbus, abx_dl'

    runHook postCheck
  '';

  passthru = {
    inherit (finalAttrs) dist requirements;
    python = python3;
    # The distribution files themselves, for anyone who wants to audit or mirror them.
    distFiles = files;
  };

  meta = with lib; {
    description = "Self-hosted web archiving (all your bookmarks, with a copy of every page)";
    homepage = "https://archivebox.io";
    changelog = "https://github.com/ArchiveBox/ArchiveBox/blob/${finalAttrs.version}/CHANGELOG.md";
    license = licenses.mit;
    mainProgram = "archivebox";
    # The interpreter assertion below is the maintenance note; keep scripts/archivebox-lock.py in
    # sync with nixpkgs bumps.
    broken = interpreterMismatch;
    platforms = platforms.linux;
  };
})
