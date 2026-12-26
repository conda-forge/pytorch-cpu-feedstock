#!/bin/bash

set -ex

echo "#########################################################################"
echo "Building ${PKG_NAME} (py: ${PY_VER}) using BLAS implementation $blas_impl"
echo "#########################################################################"

# https://github.com/conda-forge/cmake-feedstock/issues/230
if [[ "$(uname)" == "Darwin" ]]; then
    find "${BUILD_PREFIX}"/bin -type f -links +1 -exec sh -c 'cp -p "$1" "$1.tmp" && mv -f "$1.tmp" "$1"' _ {} \;
fi

# This is used to detect if it's in the process of building pytorch
export IN_PYTORCH_BUILD=1

# https://github.com/conda-forge/pytorch-cpu-feedstock/issues/243
# https://github.com/pytorch/pytorch/blob/v2.3.1/setup.py#L341
export PACKAGE_TYPE=conda

# The compiler activation embeds ${PKG_NAME} into -fdebug-prefix-map; keep the flags
# identical to the libtorch stage, otherwise ninja recompiles all of libtorch as soon
# as the first non-3.14 python output reconfigures CMake.
if [[ "$PKG_NAME" == "pytorch" ]]; then
  for var in CFLAGS CXXFLAGS DEBUG_CFLAGS DEBUG_CXXFLAGS; do
    [[ -n "${!var:-}" ]] || continue
    export "${var}=${!var//\/conda\/pytorch-/\/conda\/libtorch-}"
  done
fi

# uncomment to debug cmake build
# export CMAKE_VERBOSE_MAKEFILE=1

export USE_CUFILE=0
export USE_NUMA=0
export USE_ITT=0

#################### ADJUST COMPILER AND LINKER FLAGS #####################
# Pytorch's build system doesn't like us setting the c++ standard through CMAKE_CXX_FLAGS
# and will issue a warning.  We need to use at least C++17 to match the abseil ABI, see
# https://github.com/conda-forge/abseil-cpp-feedstock/issues/45, which pytorch 2.5 uses already:
# https://github.com/pytorch/pytorch/blob/v2.5.1/CMakeLists.txt#L36-L48
export CXXFLAGS="$(echo $CXXFLAGS | sed 's/-std=c++[0-9][0-9]//g')"
# The below three lines expose symbols that would otherwise be hidden or
# optimised away. They were here before, so removing them would potentially
# break users' programs
export CFLAGS="$(echo $CFLAGS | sed 's/-fvisibility-inlines-hidden//g')"
export CXXFLAGS="$(echo $CXXFLAGS | sed 's/-fvisibility-inlines-hidden//g')"
# ignore warnings; blows up the logs for no benefit; they need to be fixed upstream
export CXXFLAGS="$CXXFLAGS -w"

export LDFLAGS="$(echo $LDFLAGS | sed 's/-Wl,--as-needed//g')"
# The default conda LDFLAGs include -Wl,-dead_strip_dylibs, which removes all the
# MKL sequential, core, etc. libraries, resulting in a "Symbol not found: _mkl_blas_caxpy"
# error on osx-64.
export LDFLAGS="$(echo $LDFLAGS | sed 's/-Wl,-dead_strip_dylibs//g')"
export LDFLAGS_LD="$(echo $LDFLAGS_LD | sed 's/-dead_strip_dylibs//g')"
if [[ "$c_compiler" == "clang" ]]; then
    export CXXFLAGS="$CXXFLAGS -Wno-deprecated-declarations -Wno-unknown-warning-option -Wno-error=unused-command-line-argument -Wno-error=vla-cxx-extension"
    export CFLAGS="$CFLAGS -Wno-deprecated-declarations -Wno-unknown-warning-option -Wno-error=unused-command-line-argument -Wno-error=vla-cxx-extension"
else
    export CXXFLAGS="$CXXFLAGS -Wno-deprecated-declarations -Wno-error=maybe-uninitialized"
    export CFLAGS="$CFLAGS -Wno-deprecated-declarations -Wno-error=maybe-uninitialized"
fi

# This is not correctly found for linux-aarch64 since pytorch 2.0.0 for some reason
export _GLIBCXX_USE_CXX11_ABI=1

if [[ "$target_platform" == "osx-64" ]]; then
  export CXXFLAGS="$CXXFLAGS -DTARGET_OS_OSX=1"
  export CFLAGS="$CFLAGS -DTARGET_OS_OSX=1"
elif [[ "$target_platform" == linux-* ]]; then
    # Explicitly force non-executable stack to fix compatibility with glibc 2.41, due to:
    # ittptmark64.S.o: missing .note.GNU-stack section implies executable stack
    LDFLAGS="${LDFLAGS} -Wl,-z,noexecstack"
fi

# Dynamic libraries need to be lazily loaded so that torch
# can be imported on system without a GPU
LDFLAGS="${LDFLAGS//-Wl,-z,now/-Wl,-z,lazy}"

################ CONFIGURE CMAKE FOR CONDA ENVIRONMENT ###################
export CMAKE_GENERATOR=Ninja
export CMAKE_LIBRARY_PATH=$PREFIX/lib:$PREFIX/include:$CMAKE_LIBRARY_PATH
export CMAKE_PREFIX_PATH=$PREFIX
export CMAKE_BUILD_TYPE=Release

export PYTORCH_BUILD_VERSION=$PKG_VERSION
# Always pass 0 to avoid appending ".post" to version string.
# https://github.com/conda-forge/pytorch-cpu-feedstock/issues/315
export PYTORCH_BUILD_NUMBER=0

export INSTALL_TEST=0
export BUILD_TEST=0

export USE_SYSTEM_SLEEF=1
# use our protobuf
export BUILD_CUSTOM_PROTOBUF=OFF
rm -rf $PREFIX/bin/protoc
export USE_SYSTEM_PYBIND11=1
export USE_SYSTEM_EIGEN_INSTALL=1
export USE_SYSTEM_FMT=1
export Python_ROOT_DIR=$PREFIX

# force using cblas_dot when cross-compiling
# (this matches the behavior to our patches)
export PYTORCH_BLAS_USE_CBLAS_DOT=ON

# search is broken and prepends sysroot to workdir paths
# let's override it
CMAKE_ARGS+=" -DIDEEP_INCLUDE_DIR=${PWD}/third_party/ideep/include"

# workaround to stop setup.py from trying to check whether we checked out
# all submodules (we don't use all of them)
rm -f .gitmodules

# prevent six from being downloaded
> third_party/NNPACK/cmake/DownloadSix.cmake

if [[ "${target_platform}" != "${build_platform}" ]]; then
    # It helps cross compiled builds without emulation support to complete
    # Use BUILD PREFIX protoc instead of the one that is from the host platform
    sed -i.bak \
        "s,IMPORTED_LOCATION_RELEASE .*/bin/protoc,IMPORTED_LOCATION_RELEASE \"${BUILD_PREFIX}/bin/protoc," \
        ${PREFIX}/lib/cmake/protobuf/protobuf-targets-release.cmake
    # Let CMake run the python in $PREFIX to identify it (version, ABI, free-threading).
    # In our cross builds that python runs on the build machine, so the "emulator" is
    # just `env`; policy CMP0190=NEW makes FindPython use it instead of skipping the check.
    CMAKE_ARGS+=" -DCMAKE_POLICY_DEFAULT_CMP0190=NEW -DCMAKE_CROSSCOMPILING_EMULATOR=env"
fi

# I don't know where this folder comes from, but it's interfering with the build in osx-64
rm -rf $PREFIX/git

if [[ "${CI}" == "github_actions" ]]; then
    # Scale parallelism with the runner, but cap it by available memory to
    # avoid getting OOM-killed. libtorch memory per job (GB), by build type:
    #
    #              | measured at 16-32 jobs | assumed here
    #   CUDA       | 4.1-5.2                | 7
    #   no CUDA    | 1.4                    | 3
    #
    # MAX_JOBS is the RAM divided by the assumed value, capped at CPU_COUNT.
    if [[ "${cuda_compiler_version:-None}" != "None" ]]; then
        gb_per_job=7
    else
        gb_per_job=3
    fi
    # Decimal GB: a "64GB" runner reports 62.85GiB (~67GB), which GiB would
    # floor to 62 GB.
    if [[ "$(uname)" == "Darwin" ]]; then
        mem_gb=$(( $(sysctl -n hw.memsize) / 1000 / 1000 / 1000 ))
    else
        mem_gb=$(awk '/MemTotal/ {print int($2 / 1000 / 1000)}' /proc/meminfo)
    fi
    max_jobs_by_mem=$(( mem_gb / gb_per_job ))
    export MAX_JOBS=$(( max_jobs_by_mem < CPU_COUNT ? max_jobs_by_mem : CPU_COUNT ))
    export MAX_JOBS=$(( MAX_JOBS > 1 ? MAX_JOBS : 1 ))
elif [[ "${CI}" == "azure" ]]; then
    export MAX_JOBS=${CPU_COUNT}
else
    # Leave a spare core for other tasks, per common practice.
    # Reducing further can help with out-of-memory errors.
    export MAX_JOBS=$((CPU_COUNT > 1 ? CPU_COUNT - 1 : 1))
fi

case "$blas_impl" in
    "generic")
        # Fake openblas
        export BLAS=OpenBLAS
        export OpenBLAS_HOME=${PREFIX}
        ;;
    "mkl")
        export BLAS=MKL
        ;;
    *)
        echo "[ERROR] Unsupported BLAS implementation '${blas_impl}'" >&2
        exit 1
        ;;
esac

if [[ "$PKG_NAME" == "pytorch" ]]; then
  # Trick Cmake into thinking python hasn't changed
  sed "s/3\.14/$PY_VER/g" build/CMakeCache.txt.orig > build/CMakeCache.txt
  sed -i.bak "s/3;14/${PY_VER%.*};${PY_VER#*.}/g" build/CMakeCache.txt
  sed -i.bak "s/cpython-314/cpython-${PY_VER%.*}${PY_VER#*.}/g" build/CMakeCache.txt
fi

# MacOS build is simple, and will not be for CUDA
if [[ "$OSTYPE" == "darwin"* ]]; then
    export USE_CUDA=0

    # Produce macOS builds with torch.distributed support.
    # This is enabled by default on Linux, but disabled by default on macOS,
    # because it requires an non-bundled compile-time dependency (libuv
    # through gloo). This dependency is made available through meta.yaml, so
    # we can override the default and set USE_DISTRIBUTED=1.
    export USE_DISTRIBUTED=1

    if [[ "$target_platform" == "osx-arm64" ]]; then
        # MKLDNN did not support on Apple M1 at the time support Apple M1
        # was added. Revisit later
        export USE_MKLDNN=0

        # `xcrun metal` ignores CONDA_BUILD_SYSROOT, and reads SDKROOT
        export SDKROOT="${CONDA_BUILD_SYSROOT}"
        # pytorch builds without its Metal kernels, with no error, if it cannot
        # find the Metal compiler. That comes from the active Xcode, which may
        # lack the optional Metal Toolchain component.
        if ! xcrun metal --version >/dev/null 2>&1 || ! xcrun metallib --version >/dev/null 2>&1; then
            echo "xcrun cannot find metal or metallib. Install the Metal Toolchain with:"
            echo "    xcodebuild -downloadComponent MetalToolchain"
            exit 1
        fi
    fi
elif [[ ${cuda_compiler_version} != "None" ]]; then
    if [[ "$target_platform" == "linux-aarch64" ]]; then
        # https://github.com/pytorch/pytorch/pull/121975
        # https://github.com/conda-forge/pytorch-cpu-feedstock/issues/264
        export USE_PRIORITIZED_TEXT_FOR_LD=1
    fi
    # Even though cudnn is used for CUDA builds, it's good to enable
    # for MKLDNN for CUDA builds when CUDA builds are used on a machine
    # with no NVIDIA GPUs.
    export USE_MKLDNN=1
    export USE_CUDA=1
    export USE_CUFILE=1
    # PyTorch has multiple different bits of logic finding CUDA, override
    # all of them.
    export CUDAToolkit_BIN_DIR=${BUILD_PREFIX}/bin
    export CUDAToolkit_ROOT_DIR=${PREFIX}
    # for CUPTI
    export CUDA_TOOLKIT_ROOT_DIR=${PREFIX}
    export CUDAToolkit_ROOT=${PREFIX}
    case ${target_platform} in
        linux-64)
            CUDA_TARGET=x86_64-linux
            ;;
        linux-aarch64)
            if [[ "${arm_variant_type}" == "tegra" ]]; then
                CUDA_TARGET=aarch64-linux
            else
                CUDA_TARGET=sbsa-linux
            fi
            ;;
        *)
            echo "unknown CUDA arch, edit build.sh"
            exit 1
    esac
    export CUDAToolkit_TARGET_DIR=${PREFIX}/targets/${CUDA_TARGET}
    sed -i -e "s,@CUDA_TARGET@,${CUDA_TARGET}," torch/_inductor/cpp_builder.py
    sed -i -e "s,@CUDA_TARGET@,${CUDA_TARGET}," torch/utils/cpp_extension.py

    export TORCH_NVCC_FLAGS="-Xfatbin -compress-all"

    # Compatibility matrix for update: https://en.wikipedia.org/wiki/CUDA#GPUs_supported
    # Warning from pytorch v1.12.1: In the future we will require one to
    # explicitly pass TORCH_CUDA_ARCH_LIST to cmake instead of implicitly
    # setting it as an env variable.
    # Doing this is nontrivial given that we're using setup.py as an entry point, but should
    # be addressed to pre-empt upstream changing it, as it probably won't result in a failed
    # configuration.
    #
    # See:
    # https://pytorch.org/docs/stable/cpp_extension.html (Compute capabilities)
    # https://github.com/pytorch/pytorch/blob/main/.ci/manywheel/build_cuda.sh
    if [[ "${arm_variant_type}" == "tegra" ]]; then
        # Only build for the 8.7 architecture, which is the one used by Jetson Orin.
        # The Jetson Thor lineup will start supporting 11.0 using CUDA 13 which doesn't require the tegra variant.
        export TORCH_CUDA_ARCH_LIST="8.7+PTX"
    else
        case ${cuda_compiler_version} in
            12.[89])
                export TORCH_CUDA_ARCH_LIST="5.0;6.0;7.0;7.5;8.0;8.6;9.0;10.0;12.0+PTX"
                ;;
            13.[01234])
                if [[ "${target_platform}" == "linux-aarch64" ]]; then
                    # No tegra variant from CUDA 13 on, so cover Jetson Orin (8.7) here.
                    # See https://github.com/conda-forge/pytorch-cpu-feedstock/issues/527
                    export TORCH_CUDA_ARCH_LIST="7.5;8.0;8.6;8.7;9.0;10.0;11.0;12.0+PTX"
                else
                    export TORCH_CUDA_ARCH_LIST="7.5;8.0;8.6;9.0;10.0;11.0;12.0+PTX"
                fi
                # c.f. https://github.com/pytorch/pytorch/pull/161316
                export TORCH_NVCC_FLAGS="$TORCH_NVCC_FLAGS -compress-mode=size"
                ;;
            *)
                echo "No CUDA architecture list exists for CUDA v${cuda_compiler_version}. See build.sh for information on adding one."
                exit 1
        esac
    fi

    export NCCL_ROOT_DIR=$PREFIX
    export NCCL_INCLUDE_DIR=$PREFIX/include
    export USE_SYSTEM_NCCL=1
    export USE_SYSTEM_NVTX=1
    export USE_STATIC_NCCL=0
    export USE_STATIC_CUDNN=0
    export MAGMA_HOME="${PREFIX}"
    export USE_MAGMA=1
    export CUDA_VERSION=$cuda_compiler_version
    # ptxas advisories do not get ignored correctly, see
    # https://github.com/conda-forge/cuda-nvcc-feedstock/issues/60
    export CMAKE_CUDA_FLAGS="-w -Xptxas -w"
else
    if [[ "$target_platform" != *-64 ]]; then
      # Breakpad seems to not work on aarch64 or ppc64le
      # https://github.com/pytorch/pytorch/issues/67083
      export USE_BREAKPAD=0
    fi
    # MKLDNN is an Apache-2.0 licensed library for DNNs and is used
    # for CPU builds. Not to be confused with MKL.
    export USE_MKLDNN=1
    export USE_CUDA=0
    export TORCH_CUDA_ARCH_LIST=""
fi

echo '${CXX}'=${CXX}
echo '${PREFIX}'=${PREFIX}

COMMON_PIP_ARGS=(
    --no-deps --no-build-isolation -v --no-clean
    -Cbuild.verbose=true
    "-Ccmake.args=${CMAKE_ARGS// /;}"
)

case ${PKG_NAME} in
  libtorch)
    if [[ "${cuda_compiler_version}" != "None" ]]; then
        # filter out extremely noisy ptxas advisories
        $PREFIX/bin/python -m pip wheel . "${COMMON_PIP_ARGS[@]}" \
            | sed "s,${CXX},\$\{CXX\},g" \
            | sed "s,${PREFIX},\$\{PREFIX\},g" \
            | stdbuf -oL grep -vE "Advisory: Modifier '\.sp::ordered_metadata'"
    else
        $PREFIX/bin/python -m pip wheel . "${COMMON_PIP_ARGS[@]}" \
            | sed "s,${CXX},\$\{CXX\},g" \
            | sed "s,${PREFIX},\$\{PREFIX\},g"
    fi

    mkdir _libtorch
    # `python -m zipfile -e` drops the unix modes stored in the wheel (exec bits of bin/ and lib/);
    # `cmake -E tar` reads zip through libarchive and restores them, without a new dependency
    (cd _libtorch && cmake -E tar xf ../*.whl)
    mv _libtorch/torch/bin/* ${PREFIX}/bin/
    mv _libtorch/torch/lib/* ${PREFIX}/lib/
    # need to merge these now because we're using system pybind11, meaning the destination directory is not empty
    rsync -a _libtorch/torch/share/* ${PREFIX}/share/
    mv _libtorch/torch/include/{ATen,caffe2,tensorpipe,torch,c10} ${PREFIX}/include/
    rm ${PREFIX}/lib/libtorch_python.*
    rm -rf _libtorch *.whl

    # Keep the original backed up to sed later
    cp build/CMakeCache.txt build/CMakeCache.txt.orig

    if [[ "${cuda_compiler_version}" != "None" ]]; then
        for CHANGE in "activate" "deactivate"
        do
            mkdir -p "${PREFIX}/etc/conda/${CHANGE}.d"
            sed -e "s/@cf_torch_cuda_arch_list@/${TORCH_CUDA_ARCH_LIST}/g" \
            "${RECIPE_DIR}/${CHANGE}.sh" > "${PREFIX}/etc/conda/${CHANGE}.d/libtorch_${CHANGE}.sh"
        done
    fi

    ;;
  pytorch)
    $PREFIX/bin/python -m pip install . "${COMMON_PIP_ARGS[@]}" \
        | sed "s,${CXX},\$\{CXX\},g" \
        | sed "s,${PREFIX},\$\{PREFIX\},g"
    # Keep this in ${PREFIX}/lib so that the library can be found by
    # TorchConfig.cmake.
    # With upstream non-split build, `libtorch_python.so`
    # and TorchConfig.cmake are both in ${SP_DIR}/torch/lib and therefore
    # this is not needed.
    #
    # NB: we are using cp rather than mv, so that the loop below symlinks it
    # back.
    cp ${SP_DIR}/torch/lib/libtorch_python${SHLIB_EXT} ${PREFIX}/lib

    pushd $SP_DIR/torch
    # Make symlinks for libraries and headers from libtorch into $SP_DIR/torch
    # Also remove the vendorered libraries they seem to include
    # https://github.com/conda-forge/pytorch-cpu-feedstock/issues/243
    # https://github.com/pytorch/pytorch/blob/v2.3.1/setup.py#L341
    for f in bin/* lib/* share/* include/*; do
      if [[ -e "$PREFIX/$f" ]]; then
        rm -rf $f
        # do not symlink include files back
        # https://github.com/conda-forge/pytorch-cpu-feedstock/issues/447#issuecomment-3712968499
        if [[ ${f} != include/* ]]; then
          ln -sf $PREFIX/$f $PWD/$f
        fi
      fi
    done
    popd
    ;;
  *)
    echo "Unknown package name, edit build.sh"
    exit 1
esac
