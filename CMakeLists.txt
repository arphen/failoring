cmake_minimum_required(VERSION 3.16)
project(failoring LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

add_library(cloth_core STATIC
  cloth_core/src/cloth.cpp
  cloth_core/src/cloth_implicit.cpp
  cloth_core/src/cloth_static.cpp
  cloth_core/src/cloth_friction.cpp
  cloth_core/src/cloth_vbd.cpp
  cloth_core/src/linear_ext.cpp
  cloth_core/src/cloth_contact_al.cpp
  cloth_core/src/cloth_amg.cpp
  cloth_core/src/cloth_gpu_model.cpp
  cloth_core/src/mesher.cpp
  cloth_core/src/material.cpp
  cloth_core/src/mesh_sizing.cpp
  cloth_core/src/sparse_chol.cpp
  cloth_core/src/metrics.cpp
  cloth_core/src/sdf_grid.cpp
  cloth_core/src/skin.cpp
  cloth_core/src/cloth_skin.cpp
  cloth_core/src/barrier_contact.cpp
  cloth_core/src/barrier_ccd.cpp
  cloth_core/src/barrier_selfcontact.cpp
  cloth_core/src/cloth_barrier.cpp)
target_include_directories(cloth_core PUBLIC cloth_core/include)
target_compile_options(cloth_core PRIVATE -Wall -Wextra)

# Optional threading of the SDF bake (sdf_grid.cpp uses #pragma omp only under #ifdef _OPENMP). Off by default.
option(FL_OPENMP "Build cloth_core with OpenMP (parallel parts of the SDF bake)" OFF)
if(FL_OPENMP)
  find_package(OpenMP REQUIRED COMPONENTS CXX)
  target_link_libraries(cloth_core PUBLIC OpenMP::OpenMP_CXX)
endif()

# Crochet core: yarn data, pattern language, stitch graph, mesh and scenes.
# Static and Godot-free; it links cloth_core but cloth_core does not depend on it.
add_library(crochet_core STATIC
  crochet_core/src/yarn.cpp
  crochet_core/src/stitch_model.cpp
  crochet_core/src/parse.cpp
  crochet_core/src/graph.cpp
  crochet_core/src/crochet_mesh.cpp
  crochet_core/src/crochet_model.cpp
  crochet_core/src/crochet_layout.cpp
  crochet_core/src/snapshot.cpp
  crochet_core/src/crochet_relax.cpp
  crochet_core/src/crochet_scene.cpp
  crochet_core/src/crochet_metrics.cpp
  crochet_core/src/crochet_session.cpp
  crochet_core/src/crochet_run.cpp
  crochet_core/src/crochet_calibration.cpp
  crochet_core/src/crochet_hinge_fit.cpp
  crochet_core/src/crochet_rod.cpp
  crochet_core/src/yarn_render.cpp
  crochet_core/src/yarn_work.cpp
  crochet_core/src/yarn_sim.cpp)
target_include_directories(crochet_core PUBLIC crochet_core/include)
target_link_libraries(crochet_core PUBLIC cloth_core)
target_compile_options(crochet_core PRIVATE -Wall -Wextra)
# Checkpoints carry the hash of the build that wrote them. Configure-time: re-run CMake after committing to refresh it.
execute_process(COMMAND git -C "${CMAKE_SOURCE_DIR}" rev-parse HEAD OUTPUT_VARIABLE FL_GIT_HASH OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
if(NOT FL_GIT_HASH)
  set(FL_GIT_HASH "unknown")
endif()
target_compile_definitions(crochet_core PRIVATE FL_GIT_HASH="${FL_GIT_HASH}")

enable_testing()
set(FL_MATERIALS_PATH "${CMAKE_SOURCE_DIR}/materials/fabrics.json")
set(FL_YARNS_PATH "${CMAKE_SOURCE_DIR}/materials/yarns.json")
set(FL_PATTERNS_DIR "${CMAKE_SOURCE_DIR}/patterns")
set(FL_OUT_DIR "${CMAKE_SOURCE_DIR}/out")

foreach(t test_basics test_cantilever test_drape test_garment test_sdf_grid test_soft_skin test_barrier test_passthrough test_layers test_skin_barrier test_wedge test_static test_friction test_intrinsic test_sleep)
  add_executable(${t} cloth_core/tests/${t}.cpp)
  target_link_libraries(${t} PRIVATE cloth_core)
  target_compile_definitions(${t} PRIVATE FL_MATERIALS_PATH="${FL_MATERIALS_PATH}" FL_OUT_DIR="${FL_OUT_DIR}")
  add_test(NAME ${t} COMMAND ${t})
endforeach()

# crochet_core test: links crochet_core and reads the yarn database.
add_executable(test_crochet_yarn crochet_core/tests/test_crochet_yarn.cpp)
target_link_libraries(test_crochet_yarn PRIVATE crochet_core)
target_include_directories(test_crochet_yarn PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_yarn PRIVATE FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_yarn COMMAND test_crochet_yarn)

# crochet_core test: the Cosserat rod solver of yarn mode (docs/YARN_MODE_PLAN.md, phase Y1).
add_executable(test_crochet_rod crochet_core/tests/test_crochet_rod.cpp)
target_link_libraries(test_crochet_rod PRIVATE crochet_core)
target_include_directories(test_crochet_rod PRIVATE cloth_core/tests)
add_test(NAME test_crochet_rod COMMAND test_crochet_rod)

# crochet_core test: yarn mode's builder (cursor, pattern text, threading of every finger, one loop, skip, determinism).
add_executable(test_crochet_yarn_sim crochet_core/tests/test_crochet_yarn_sim.cpp)
target_link_libraries(test_crochet_yarn_sim PRIVATE crochet_core)
target_include_directories(test_crochet_yarn_sim PRIVATE cloth_core/tests)
add_test(NAME test_crochet_yarn_sim COMMAND test_crochet_yarn_sim)

add_executable(test_chain_judge crochet_core/tests/test_chain_judge.cpp)
target_link_libraries(test_chain_judge PRIVATE crochet_core)
target_include_directories(test_chain_judge PRIVATE cloth_core/tests)
add_test(NAME test_chain_judge COMMAND test_chain_judge)

add_executable(test_crochet_yarn_work crochet_core/tests/test_crochet_yarn_work.cpp)
target_link_libraries(test_crochet_yarn_work PRIVATE crochet_core)
target_include_directories(test_crochet_yarn_work PRIVATE cloth_core/tests)
add_test(NAME test_crochet_yarn_work COMMAND test_crochet_yarn_work)

# crochet_core test: the stitch mechanics model (plan section 4).
add_executable(test_crochet_model crochet_core/tests/test_crochet_model.cpp)
target_link_libraries(test_crochet_model PRIVATE crochet_core)
target_include_directories(test_crochet_model PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_model PRIVATE FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_model COMMAND test_crochet_model)

# crochet_core test: the CrochetPARADE export importer plus `#!` extension
# lines (the decision-B bridge, plan sections 5.0/5.1). Reads the committed
# exports under patterns/: no node at test time.
add_executable(test_crochet_parse crochet_core/tests/test_crochet_parse.cpp)
target_link_libraries(test_crochet_parse PRIVATE crochet_core)
target_include_directories(test_crochet_parse PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_parse PRIVATE FL_PATTERNS_DIR="${FL_PATTERNS_DIR}")
add_test(NAME test_crochet_parse COMMAND test_crochet_parse)

# crochet_core test: the mesh topology (plan sections 6.1-6.4, hygiene test 6.10.4):
# faces, rest shapes and orientation of every fixture. Reads the committed exports
# and the yarn database; no node at test time.
add_executable(test_crochet_mesh crochet_core/tests/test_crochet_mesh.cpp)
target_link_libraries(test_crochet_mesh PRIVATE crochet_core)
target_include_directories(test_crochet_mesh PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_mesh PRIVATE FL_PATTERNS_DIR="${FL_PATTERNS_DIR}" FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_mesh COMMAND test_crochet_mesh)

# crochet_core test: the initial layout of every fixture (plan section 6.8). Writes PNG snapshots when
# FL_LAYOUT_SHOTS names a directory (docs/crochet-shots/layout/ holds the committed set).
add_executable(test_crochet_layout crochet_core/tests/test_crochet_layout.cpp)
target_link_libraries(test_crochet_layout PRIVATE crochet_core)
target_include_directories(test_crochet_layout PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_layout PRIVATE FL_PATTERNS_DIR="${FL_PATTERNS_DIR}" FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_layout COMMAND test_crochet_layout)

# crochet_core test: relaxation of the layouts and the geometry tests of plan section 6.10 (swatch, circle,
# tube, hinge sign, pouch). Runs real simulations (~1.5 min, the pouch relaxation dominates).
add_executable(test_crochet_relax crochet_core/tests/test_crochet_relax.cpp)
target_link_libraries(test_crochet_relax PRIVATE crochet_core)
target_include_directories(test_crochet_relax PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_relax PRIVATE FL_PATTERNS_DIR="${FL_PATTERNS_DIR}" FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_relax COMMAND test_crochet_relax)

# crochet_core test: scenes of a relaxed model (hang_pin, hang_peg) and plan section 7.4 test 3 for the pouch.
# Runs real simulations (relaxation + two settles).
add_executable(test_crochet_scene crochet_core/tests/test_crochet_scene.cpp)
target_link_libraries(test_crochet_scene PRIVATE crochet_core)
target_include_directories(test_crochet_scene PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_scene PRIVATE FL_PATTERNS_DIR="${FL_PATTERNS_DIR}" FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_scene COMMAND test_crochet_scene)

# crochet_core test: the swatch calibration (plan section 10).
add_executable(test_crochet_calibration crochet_core/tests/test_crochet_calibration.cpp)
target_link_libraries(test_crochet_calibration PRIVATE crochet_core)
target_include_directories(test_crochet_calibration PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_calibration PRIVATE FL_PATTERNS_DIR="${FL_PATTERNS_DIR}" FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_calibration COMMAND test_crochet_calibration)

# crochet_core test: the hinge fit (plan section 10.5).
add_executable(test_crochet_hinge_fit crochet_core/tests/test_crochet_hinge_fit.cpp)
target_link_libraries(test_crochet_hinge_fit PRIVATE crochet_core)
target_include_directories(test_crochet_hinge_fit PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_hinge_fit PRIVATE FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_hinge_fit COMMAND test_crochet_hinge_fit)

# crochet_core test: the result numbers of plan section 7.5 (JSON keys, 90 degree fold, strain, the hung pouch).
add_executable(test_crochet_metrics crochet_core/tests/test_crochet_metrics.cpp)
target_link_libraries(test_crochet_metrics PRIVATE crochet_core)
target_include_directories(test_crochet_metrics PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_metrics PRIVATE FL_PATTERNS_DIR="${FL_PATTERNS_DIR}" FL_YARNS_PATH="${FL_YARNS_PATH}")
add_test(NAME test_crochet_metrics COMMAND test_crochet_metrics)

# The command line tool of plan section 7.1: pattern -> relax -> hang -> load -> metrics, OBJ and PNG.
add_executable(crochet_cli crochet_core/cli/crochet_cli.cpp)
target_link_libraries(crochet_cli PRIVATE crochet_core)

# crochet_core test: runCrochet and the crochet_cli tool (exit codes, JSON / OBJ / PNG outputs, every relax-only fixture, the pouch).
add_executable(test_crochet_cli crochet_core/tests/test_crochet_cli.cpp)
target_link_libraries(test_crochet_cli PRIVATE crochet_core)
add_dependencies(test_crochet_cli crochet_cli)
target_include_directories(test_crochet_cli PRIVATE cloth_core/tests)
target_compile_definitions(test_crochet_cli PRIVATE FL_PATTERNS_DIR="${FL_PATTERNS_DIR}" FL_YARNS_PATH="${FL_YARNS_PATH}" FL_OUT_DIR="${FL_OUT_DIR}" FL_CLI_PATH="$<TARGET_FILE:crochet_cli>")
add_test(NAME test_crochet_cli COMMAND test_crochet_cli)

# Native timing (not in ctest): cmake -DFL_BENCH=ON, then build/bench_native.
option(FL_BENCH "Build the native timing benchmark (bench_native), not run by ctest" OFF)
if(FL_BENCH)
  add_executable(bench_native cloth_core/tests/bench_native.cpp)
  target_link_libraries(bench_native PRIVATE cloth_core)
  target_compile_definitions(bench_native PRIVATE FL_MATERIALS_PATH="${FL_MATERIALS_PATH}")
  add_executable(bench_bake cloth_core/tests/bench_bake.cpp)
  target_link_libraries(bench_bake PRIVATE cloth_core)
  # rest stability (docs/RESEARCH_RESULTS_SOLVER.md, change 1): step size, excursion and time-to-rest of the Newton and fast policies
  add_executable(bench_rest cloth_core/tests/bench_rest.cpp)
  target_link_libraries(bench_rest PRIVATE cloth_core)
  target_compile_definitions(bench_rest PRIVATE FL_MATERIALS_PATH="${FL_MATERIALS_PATH}")
  # bending audit: the Peirce cantilever against the mesh size, in the regime garments live in (docs/REST_HANDOFF.md)
  add_executable(bench_peirce cloth_core/tests/bench_peirce.cpp)
  target_link_libraries(bench_peirce PRIVATE cloth_core)
  target_compile_definitions(bench_peirce PRIVATE FL_MATERIALS_PATH="${FL_MATERIALS_PATH}")
endif()

# yarn mode: builds a piece of crochet one hook action at a time and writes PNG views (docs/YARN_MODE_PLAN.md, phase Y2)
add_executable(yarn_cli crochet_core/cli/yarn_cli.cpp)
target_link_libraries(yarn_cli PRIVATE crochet_core)

# yarn mode: searches the lattice's design parameters for clean threading and no overlap
add_executable(yarn_tune crochet_core/cli/yarn_tune.cpp)
target_link_libraries(yarn_tune PRIVATE crochet_core)

# yarn mode: a bounded physical simulation of a chain stitch (a hook, a loop, a yarn over, a pull through)
add_executable(yarn_presim crochet_core/cli/yarn_presim.cpp)
target_link_libraries(yarn_presim PRIVATE crochet_core)

# yarn mode: the process simulator (the hook makes the slip knot and the stitches; nothing is placed)
add_executable(yarn_sim crochet_core/cli/yarn_sim.cpp)
target_link_libraries(yarn_sim PRIVATE crochet_core)

# yarn mode: does inflating the yarn under contact untangle the design? (an experiment)
add_executable(yarn_relax crochet_core/cli/yarn_relax.cpp)
target_link_libraries(yarn_relax PRIVATE crochet_core)
