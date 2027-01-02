# SPDX-License-Identifier: LGPL-3.0-only. Copyright (C) 2026 Grant McNaught. Part of the Pinedra ES2 profile's Mesa driver, see COPYING.LESSER
# the C model needs 128-bit integers, so a 32-bit build has only the core in the FPGA
pinedra_model = host_machine.cpu_family() != 'arm'
libpinedra = static_library(
  'pinedra',
  files('mf_compile.c', 'mf_hw.c', 'mf_rate.c', 'dev.c', 'tv.c', 'cpu.c', 'mf_context.c', 'mf_resource.c', 'mf_screen.c', 'mf_thread.c', 'mf_irq.c', 'mf_help.c', 'mf_direct.c', 'mf_verts.c', 'mf_again.c', 'mf_rows.c', 'mf_vs.c', 'mf_overlay.c', 'hud_core.c', 'osd.c', 'refresh.c') + (pinedra_model ? files('pnd_es2.c') : []),
  include_directories : [inc_gallium_aux, inc_gallium, inc_include, inc_src],
  c_args : ['-Wno-unused-parameter', '-ffp-contract=off'] + (pinedra_model ? ['-DPND_ES2_MODEL'] : []),
  gnu_symbol_visibility : 'hidden',
  dependencies : idep_nir,
)
driver_pinedra = declare_dependency(compile_args : '-DGALLIUM_PINEDRA', link_with : libpinedra)
