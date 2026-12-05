# Image for the Tiny Tapeout precheck (tt/precheck/precheck.py) on this host: the LibreLane image plus the Python modules it lacks.
# The LibreLane image already has the klayout and magic programs and the klayout / yaml Python modules.
# precheck.py needs three more things, none of them in the image (checked 5 Dec 2026):
#   gdstk (imported first) with numpy, and the command yowasp-yosys (the "Verilog syntax check" calls it).
# Built by tools/precheck/run_precheck.sh when the image is missing. Nothing is installed on the host.
#
# What differs from tt/precheck/requirements.txt, and why (Python of the image: 3.13.13 from Nix, no pip module, no /lib):
#   - gdstk 0.9.56 instead of 0.9.52: 0.9.52 has wheels up to cp312 only (PyPI), 0.9.56 is the first release with a cp313 wheel.
#   - numpy 2.3.5 instead of 1.26.4: numpy 1.26.4 has no cp313 wheel.
#   - pip is the wheel that Python's own ensurepip carries (python3 -m pip does not exist in the image).
#   - the wheel of gdstk needs libz.so.1 and libstdc++.so.6 from the system; the image has them only in /nix/store, so they are
#     linked into gdstk.libs/, which is on the RUNPATH of the gdstk module. LD_LIBRARY_PATH is not touched (klayout and magic keep theirs).
# click, platformdirs, wasmtime, yowasp-runtime and yowasp-yosys are the versions of requirements.txt. The packages go into a separate
# directory that is put on PYTHONPATH, so the Nix Python environment of the image stays untouched.
# The base is pinned by digest (the tag ghcr.io/librelane/librelane:3.1.0.dev4 resolved to this digest on this host on 5 Dec 2026:
# docker image inspect --format '{{json .RepoDigests}}'). The PyPI packages below are pinned by version, not by hash.
FROM ghcr.io/librelane/librelane@sha256:af2405f5d48d8fe14d406ecce913811177a95e365e3b625859677307cace2469
ARG GDSTK_VERSION=0.9.56
ARG NUMPY_VERSION=2.3.5
USER root
RUN set -e; \
    PIPWHL=$(python3 -c 'import ensurepip,glob,os;print(glob.glob(os.path.join(os.path.dirname(ensurepip.__file__),"_bundled","pip-*.whl"))[0])'); \
    python3 "$PIPWHL/pip" install --no-cache-dir --root-user-action=ignore --target /opt/precheck-site \
        "gdstk==${GDSTK_VERSION}" "numpy==${NUMPY_VERSION}" \
        click==8.3.1 platformdirs==4.9.4 wasmtime==42.0.0 yowasp-runtime==1.88 yowasp-yosys==0.63.0.0.post1107; \
    ln -s "$(find /nix/store -maxdepth 3 -name libz.so.1 | head -n 1)" /opt/precheck-site/gdstk.libs/libz.so.1; \
    ln -s "$(find /nix/store -maxdepth 3 -name 'libstdc++.so.6' | head -n 1)" /opt/precheck-site/gdstk.libs/libstdc++.so.6; \
    PYTHONPATH=/opt/precheck-site python3 -c 'import gdstk, numpy; print("gdstk", gdstk.__version__, "numpy", numpy.__version__)'
ENV PYTHONPATH=/opt/precheck-site
ENV PATH=/opt/precheck-site/bin:${PATH}
