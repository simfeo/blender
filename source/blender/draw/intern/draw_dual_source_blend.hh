/* SPDX-FileCopyrightText: 2026 Blender Authors
 *
 * SPDX-License-Identifier: GPL-2.0-or-later */

/** \file
 * \ingroup draw
 */

#pragma once

#include "GPU_capabilities.hh"

#include "draw_pass.hh"

namespace blender::draw {

/**
 * Full-screen resolve that blends as `DST * src1 + src0` (#DRW_STATE_BLEND_CUSTOM). Without
 * dual-source blending (ARM Mali under Vulkan) the same result takes two draws: multiply the
 * destination by `src1`, then add `src0`. The shader must copy `src1` into `src0` when the bool
 * push constant `swap_constant` is set. Its resources must already be bound.
 */
template<typename PassT>
void dual_source_resolve_draw(PassT &pass, DRWState state, const char *swap_constant)
{
  if (GPU_dual_source_blend_support()) {
    pass.state_set(state | DRW_STATE_BLEND_CUSTOM);
    pass.push_constant(swap_constant, false);
    pass.draw_procedural(GPU_PRIM_TRIS, 1, 3);
    return;
  }
  pass.state_set(state | DRW_STATE_BLEND_MUL);
  pass.push_constant(swap_constant, true);
  pass.draw_procedural(GPU_PRIM_TRIS, 1, 3);
  pass.state_set(state | DRW_STATE_BLEND_ADD_FULL);
  pass.push_constant(swap_constant, false);
  pass.draw_procedural(GPU_PRIM_TRIS, 1, 3);
}

}  // namespace blender::draw
