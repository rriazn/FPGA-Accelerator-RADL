/* Software stand-in of the conv accelerator behind a platform_t, for developing the ARM code without the board
 * it models the register file of axi_lite_regs and the result of conv_engine_v1 (same layouts and int32 output)
 * the conv runs when the polls of STATUS have counted down, so a driver that reads the output early gets garbage
 * CYCLES is the MAC count of the layer, not the clocks of the hardware
 * after sim_load_rom it is the VERSION 2 accelerator: weights from the ROM images, W_BASE and B_BASE are ROM offsets
 * after sim_load_rom16 it is the VERSION 3 accelerator: 16 lanes, weights from w16_rom.mem, W_BASE is a word index, it refuses what conv_engine_v2 refuses with G_ARRAY */
#ifndef ACCEL_SIM_H
#define ACCEL_SIM_H

#include "accel.h"

typedef struct sim sim_t;

sim_t *sim_create(size_t arena_bytes);
void sim_destroy(sim_t *s);
platform_t sim_platform(sim_t *s);
/* load w_rom.mem and b_rom.mem from export_dir, 0 on success, -1 if a file is missing or empty */
int sim_load_rom(sim_t *s, const char *export_dir);
/* load w16_rom.mem and b_rom.mem from export_dir, 0 on success, -1 if a file is missing, empty or malformed */
int sim_load_rom16(sim_t *s, const char *export_dir);
/* layers run and MACs done since the creation */
void sim_stats(const sim_t *s, unsigned long *layers, unsigned long long *macs);

#endif
