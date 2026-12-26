@echo On
setlocal enabledelayedexpansion

@REM This is used to detect if it's in the process of building pytorch
set IN_PYTORCH_BUILD=1

@REM The PyTorch test suite includes some symlinks, which aren't resolved on Windows, leading to packaging errors.
@REM ATTN! These change and have to be updated manually, often with each release.
@REM (no current symlinks being packaged. Leaving this information here as it took some months to find the issue. Look out
@REM for a failure with error message: "conda_package_handling.exceptions.ArchiveCreationError: <somefile> Cannot stat
@REM while writing file")

set PYTORCH_BUILD_VERSION=%PKG_VERSION%
@REM Always pass 0 to avoid appending ".post" to version string.
@REM https://github.com/conda-forge/pytorch-cpu-feedstock/issues/315
set PYTORCH_BUILD_NUMBER=0

@REM Scale parallelism with the runner, but cap it by available memory to avoid
@REM getting OOM-killed, using the same GB per job as build.sh (7 for CUDA, 3
@REM otherwise). The old fixed value of 4 was for cirun-azure-windows-2xlarge
@REM and left most of the 16 cores of the Namespace runner idle.
if not "%CI%" == "github_actions" goto :max_jobs_done
set "GB_PER_JOB=3"
if not "%cuda_compiler_version%" == "None" set "GB_PER_JOB=7"
@REM Decimal GB, as in build.sh.
for /f %%m in ('powershell -NoProfile -Command "[math]::Floor((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1e9)"') do set "MEM_GB=%%m"
if not defined MEM_GB set "MEM_GB=16"
set /a MAX_JOBS=MEM_GB / GB_PER_JOB
if %MAX_JOBS% gtr %NUMBER_OF_PROCESSORS% set "MAX_JOBS=%NUMBER_OF_PROCESSORS%"
if %MAX_JOBS% lss 1 set "MAX_JOBS=1"
echo Using MAX_JOBS=%MAX_JOBS% (%MEM_GB% GB RAM, %GB_PER_JOB% GB per job, %NUMBER_OF_PROCESSORS% CPUs)
:max_jobs_done

@REM Setup BLAS
if "%blas_impl%" == "generic" (
    @REM Fake openblas
    SET BLAS=OpenBLAS
    SET OpenBLAS_HOME=%LIBRARY_PREFIX%
) else (
    SET BLAS=MKL
)

if "%PKG_NAME%" == "pytorch" (
  set "PIP_ACTION=install"
  set "PIP_VERBOSITY=-v"
  @REM We build libtorch for a specific python version.
  @REM This ensures its only build once. However, when that version changes
  @REM we need to make sure to update that here.
  @REM Get the full python version string
  for /f "tokens=2" %%a in ('python --version 2^>^&1') do set PY_VERSION_FULL=%%a

  @REM sed -i edits in place, so start from a copy of the pristine cache.
  copy build\CMakeCache.txt.orig build\CMakeCache.txt
  if !ERRORLEVEL! neq 0 exit 1

  @REM The python headers keep the mtime from when their package was extracted,
  @REM so ninja does not always see that python changed between outputs and can
  @REM reuse objects compiled against the previous python (e.g. py312 after py311
  @REM linked a stale python311.lib pragma). Every python-dependent target
  @REM (torch_python, _C, nnapi_backend) lives in torch/CMakeLists.txt, so drop
  @REM their objects and rebuild them for each python.
  for /d %%d in (build\caffe2\torch\CMakeFiles\*.dir) do rmdir /s /q "%%d"

  @REM Replace Python314 or python314 with ie Python311 or python311
  sed -i "s/\([Pp]ython\)314/\1%CONDA_PY%/g" build/CMakeCache.txt
  if !ERRORLEVEL! neq 0 exit 1

  @REM Replace version string v3.14.2() with ie v3.11.11()
  sed -i -E "s/v3\.14\.[0-9]+/v!PY_VERSION_FULL!/g" build/CMakeCache.txt
  if !ERRORLEVEL! neq 0 exit 1

  @REM Replace interpreter properties Python;3;14;2;64 with ie Python;3;11;11;64
  sed -i -E "s/Python;3;14;[0-9]+;64/Python;!PY_VERSION_FULL:.=;!;64/g" build/CMakeCache.txt
  if !ERRORLEVEL! neq 0 exit 1

  @REM Replace cp314-win_amd64 with ie cp311-win_amd64
  sed -i "s/cp314/cp%CONDA_PY%/g" build/CMakeCache.txt
  if !ERRORLEVEL! neq 0 exit 1

  sed -i "s#numpy\\\\core\\\\include#numpy\\\\_core\\\\include#g" build/CMakeCache.txt
  if !ERRORLEVEL! neq 0 exit 1

  @REM The cache also records that libtorch's python has the GIL, so FindPython would
  @REM reject a free-threaded python. Configure from scratch for those.
  python -c "import sysconfig; raise SystemExit(bool(sysconfig.get_config_var('Py_GIL_DISABLED')))"
  if !ERRORLEVEL! neq 0 del build\CMakeCache.txt

) else (
  @REM For the main script we just build a wheel for so that the C++/CUDA
  @REM parts are built. Then they are reused in each python version.
  set "PIP_ACTION=wheel"
  set "PIP_VERBOSITY=-vvv"
)

set "BUILD_CUSTOM_PROTOBUF=OFF"
set "USE_LITE_PROTO=ON"

@REM TODO(baszalmstra): Figure out if we need these flags
SET "USE_ITT=0"
SET "USE_NUMA=0"

@REM MSVC forces NNPACK and QNNPACK off, but only after the first configure has already
@REM enabled pthreadpool for them. Every later configure then disables pthreadpool (dropping
@REM -DUSE_PTHREADPOOL and the full-path ccache launcher it sets), which changes the compile
@REM command of nearly every object and makes each pytorch output rebuild all of libtorch.
@REM Turning them off up front keeps the configuration identical across outputs.
set "USE_NNPACK=OFF"
set "USE_PYTORCH_QNNPACK=OFF"

set "USE_OPENMP=ON"

@REM Use our Pybind11, Eigen, sleef
set USE_SYSTEM_EIGEN_INSTALL=1
set USE_SYSTEM_PYBIND11=1
set USE_SYSTEM_SLEEF=1
set USE_SYSTEM_FMT=1

@REM workaround to stop setup.py from trying to check whether we checked out
@REM all submodules (we don't use all of them)
del .gitmodules

if not "%cuda_compiler_version%" == "None" (
    set USE_CUDA=1
    set USE_STATIC_CUDNN=0
    @REM NCCL is not available on windows
    set USE_NCCL=0
    set USE_STATIC_NCCL=0

    set "TORCH_NVCC_FLAGS=-Xfatbin -compress-all"

    @REM pytorch appends to CMAKE_CUDA_FLAGS before enable_language(CUDA), so the
    @REM first configure (libtorch) caches CMake's Windows default CUDA flags without
    @REM using them, and every later configure (each pytorch output) picks them up.
    @REM That changes the nvcc command of every CUDA object and recompiles all of
    @REM torch_cuda (~2.5h) in the first pytorch output. Setting the defaults up front
    @REM (forwarded as a cache entry by cmake/EnvVarForwarding.cmake) keeps them stable.
    set "CMAKE_CUDA_FLAGS=-D_WINDOWS -Xcompiler=/EHsc"

    @rem PyTorch has multiple different bits of logic finding CUDA, override
    @rem all of them.
    set "CUDAToolkit_BIN_DIR=%BUILD_PREFIX%/Library/bin"
    set "CUDAToolkit_ROOT_DIR=%LIBRARY_PREFIX%"
    @rem for CUPTI
    set "CUDA_TOOLKIT_ROOT_DIR=%LIBRARY_PREFIX%"
    set "CUDAToolkit_ROOT=%LIBRARY_PREFIX%"

    if "%cuda_compiler_version:~0,2%"=="12" (
        set "TORCH_CUDA_ARCH_LIST=5.0;6.0;7.0;7.5;8.0;8.6;9.0;10.0;12.0+PTX"
    ) else if "%cuda_compiler_version:~0,2%"=="13" (
        set "TORCH_CUDA_ARCH_LIST=7.5;8.0;8.6;9.0;10.0;11.0;12.0+PTX"
        REM c.f. https://github.com/pytorch/pytorch/pull/161316
        set "TORCH_NVCC_FLAGS=!TORCH_NVCC_FLAGS! -compress-mode=size"
    ) else (
        echo "unsupported cuda version. edit build_pytorch.bat"
        exit /b 1
    )

    set MAGMA_HOME=%LIBRARY_PREFIX%
    @REM Only prepend when non-empty to avoid leading semicolon on PATH
    if not "!CUDA_BIN_PATH!" == "" set "PATH=!CUDA_BIN_PATH!;!PATH!"
    set CUDNN_INCLUDE_DIR=%LIBRARY_PREFIX%\include
    set "CUDA_VERSION=%cuda_compiler_version%"
) else (
    set USE_CUDA=0
    @REM MKLDNN is an Apache-2.0 licensed library for DNNs and is used
    @REM for CPU builds. Not to be confused with MKL.
    set "USE_MKLDNN=1"
    set "TORCH_CUDA_ARCH_LIST="

    @REM On windows, env vars are case-insensitive and setup.py
    @REM passes all env vars starting with CUDA_*, CMAKE_* to
    @REM to cmake
    set "cuda_compiler_version="
    set "cuda_compiler="
    set "CUDA_VERSION="
)

set DISTUTILS_USE_SDK=1

set CMAKE_INCLUDE_PATH=%LIBRARY_PREFIX%\include
set LIB=%LIBRARY_PREFIX%\lib;%LIB%

@REM CMake configuration
set CMAKE_GENERATOR=Ninja
set "CMAKE_GENERATOR_TOOLSET="
set "CMAKE_GENERATOR_PLATFORM="
set "CMAKE_PREFIX_PATH=%LIBRARY_PREFIX%"
set "CMAKE_INCLUDE_PATH=%LIBRARY_INC%"
set "CMAKE_LIBRARY_PATH=%LIBRARY_LIB%"
set "CMAKE_BUILD_TYPE=Release"
@REM This is so that CMake finds the environment's Python, not another one
set Python_EXECUTABLE=%PYTHON%
set Python3_EXECUTABLE=%PYTHON%

set "INSTALL_TEST=0"
set "BUILD_TEST=0"

set "libuv_ROOT=%LIBRARY_PREFIX%"

@REM uncomment to debug cmake build
@REM set "CMAKE_VERBOSE_MAKEFILE=1"

@REM The activation script for cuda-nvcc doesnt add the CUDA_CFLAGS on windows.
@REM Therefore we do this manually here. See:
@REM https://github.com/conda-forge/cuda-nvcc-feedstock/issues/47
echo "CUDA_CFLAGS=%CUDA_CFLAGS%"
set "CUDA_CFLAGS=-I%PREFIX%/Library/include -I%BUILD_PREFIX%/Library/include"
set "CFLAGS=%CFLAGS% %CUDA_CFLAGS%"
set "CPPFLAGS=%CPPFLAGS% %CUDA_CFLAGS%"
set "CXXFLAGS=%CXXFLAGS% %CUDA_CFLAGS%"
echo "CUDA_CFLAGS=%CUDA_CFLAGS%"
echo "CXXFLAGS=%CXXFLAGS%"

@REM Configure ccache. sccache cannot wrap nvcc: 0.17 fails the fatbin combine
@REM step (mozilla/sccache#2828) and 0.18 fails on PTX-only gencodes
@REM (mozilla/sccache#2862), both of which break the CUDA compiler check.
set "CMAKE_C_COMPILER_LAUNCHER=ccache"
set "CMAKE_CXX_COMPILER_LAUNCHER=ccache"
set "CMAKE_CUDA_COMPILER_LAUNCHER=ccache"

ccache --zero-stats
if %ERRORLEVEL% neq 0 exit 1

%PYTHON% -m pip %PIP_ACTION% . --no-build-isolation --no-deps %PIP_VERBOSITY% --no-clean
if %ERRORLEVEL% neq 0 exit 1

@REM Here we split the build into two parts.
@REM
@REM Both the packages libtorch and pytorch use this same build script.
@REM - The output of the libtorch package should just contain the binaries that are
@REM   not related to Python.
@REM - The output of the pytorch package contains everything except for the
@REM   non-python specific binaries.
@REM
@REM This ensures that a user can quickly switch between python versions without the
@REM need to redownload all the large CUDA binaries.

if "%PKG_NAME%" == "libtorch" (
    @REM Extract the compiled wheel into a temporary directory
    if not exist "%SRC_DIR%\dist" mkdir %SRC_DIR%\dist
    pushd %SRC_DIR%\dist
    for /f %%f in ('dir /b /S ..\torch-*.whl') do (
        wheel unpack %%f
        if %ERRORLEVEL% neq 0 exit 1
    )

    @REM Navigate into the unpacked wheel; naming pattern of the folder is documented:
    @REM https://github.com/pypa/wheel/blob/0.45.1/src/wheel/cli/unpack.py#L11-L12
    pushd torch-*
    if %ERRORLEVEL% neq 0 exit 1

    @REM Move the binaries into the packages site-package directory
    robocopy /NP /NFL /NDL /NJH /E torch\bin\ %LIBRARY_BIN%\ torch*.dll c10.dll shm.dll
    robocopy /NP /NFL /NDL /NJH /E torch\lib\ %LIBRARY_LIB%\ torch*.lib c10.lib shm.lib
    if not "%cuda_compiler_version%" == "None" (
        robocopy /NP /NFL /NDL /NJH /E torch\bin\ %LIBRARY_BIN%\ c10_cuda.dll caffe2_nvrtc.dll
        robocopy /NP /NFL /NDL /NJH /E torch\lib\ %LIBRARY_LIB%\ c10_cuda.lib caffe2_nvrtc.lib
    )
    robocopy /NP /NFL /NDL /NJH /E torch\share\ %LIBRARY_PREFIX%\share
    for %%f in (ATen caffe2 torch c10) do (
        robocopy /NP /NFL /NDL /NJH /E torch\include\%%f %LIBRARY_INC%\%%f\
    )

    @REM Remove the python binary file, that is placed in the site-packages
    @REM directory by the specific python specific pytorch package.
    del %LIBRARY_BIN%\torch_python.* %LIBRARY_LIB%\torch_python.*
    if %ERRORLEVEL% neq 0 exit 1

    popd
    popd

    @REM Keep the original backed up to edit later
    copy build\CMakeCache.txt build\CMakeCache.txt.orig
    if %ERRORLEVEL% neq 0 exit 1

    if not "%cuda_compiler_version%" == "None" (
        @REM Copy first and substitute in place. A redirect would not do: cmd
        @REM creates the target before resolving the command, so a missing tool
        @REM leaves an empty file behind instead of failing.
        copy %RECIPE_DIR%\activate.bat %RECIPE_DIR%\activate-replaced.bat
        if !ERRORLEVEL! neq 0 exit 1

        sed -i "s/@cf_torch_cuda_arch_list@/!TORCH_CUDA_ARCH_LIST!/g" %RECIPE_DIR%\activate-replaced.bat
        if !ERRORLEVEL! neq 0 exit 1

        @REM sed exits 0 when it matches nothing, so assert the value is present.
        findstr /C:"CF_TORCH_CUDA_ARCH_LIST=!TORCH_CUDA_ARCH_LIST!" %RECIPE_DIR%\activate-replaced.bat >nul
        if !ERRORLEVEL! neq 0 (
            echo ERROR: failed to substitute cf_torch_cuda_arch_list
            exit 1
        )

        mkdir %PREFIX%\etc\conda\activate.d
        copy %RECIPE_DIR%\activate-replaced.bat %PREFIX%\etc\conda\activate.d\libtorch_activate.bat
        if !ERRORLEVEL! neq 0 exit 1

        mkdir %PREFIX%\etc\conda\deactivate.d
        copy %RECIPE_DIR%\deactivate.bat %PREFIX%\etc\conda\deactivate.d\libtorch_deactivate.bat
        if !ERRORLEVEL! neq 0 exit 1
    )

) else if "%PKG_NAME%" == "pytorch" (
    @REM Move libtorch_python and remove the other directories afterwards.
    robocopy /NP /NFL /NDL /NJH /E %SP_DIR%\torch\bin\ %LIBRARY_BIN%\ torch_python.dll
    robocopy /NP /NFL /NDL /NJH /E %SP_DIR%\torch\lib\ %LIBRARY_LIB%\ torch_python.lib
    rmdir /s /q %SP_DIR%\torch\lib
    rmdir /s /q %SP_DIR%\torch\bin
    rmdir /s /q %SP_DIR%\torch\share
    for %%f in (ATen caffe2 torch c10) do (
        rmdir /s /q %SP_DIR%\torch\include\%%f
    )

    @REM Copy libtorch_python.lib back -- that's much easier than the for loop
    @REM needed to remove everything else.
    mkdir %SP_DIR%\torch\lib
    robocopy /NP /NFL /NDL /NJH /E /MOV %LIBRARY_LIB%\ %SP_DIR%\torch\lib\ torch_python.lib
)

@REM Show the ccache stats.
ccache --show-stats
