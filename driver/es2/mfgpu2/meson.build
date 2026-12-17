# SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught. Part of the mfgpu2 Mesa driver, see COPYING.LESSER
# the C model needs 128-bit integers, so a 32-bit build has only the core in the FPGA
mfgpu2_model = host_machine.cpu_family() != 'arm'
libmfgpu2 = static_library(
  'mfgpu2',
  files('mf_compile.c', 'mf_hw.c', 'dev.c', 'mf_context.c', 'mf_resource.c', 'mf_screen.c', 'mf_thread.c', 'mf_direct.c', 'mf_vs.c') + (mfgpu2_model ? files('mfgpu2.c') : []),
  include_directories : [inc_gallium_aux, inc_gallium, inc_include, inc_src],
  c_args : ['-Wno-unused-parameter', '-ffp-contract=off'] + (mfgpu2_model ? ['-DMFGPU2_MODEL'] : []),
  gnu_symbol_visibility : 'hidden',
  dependencies : idep_nir,
)
driver_mfgpu2 = declare_dependency(compile_args : '-DGALLIUM_MFGPU2', link_with : libmfgpu2)
