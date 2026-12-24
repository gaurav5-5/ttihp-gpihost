// SPDX-License-Identifier: Apache-2.0
// chip_addon.cc: the GPIHost RTL, compiled by Verilator, as a Node.js module.
// step(clk, rst_n, ui_in, uio_in) applies the pins, evaluates the chip once and returns
// uo_out | uio_out << 8 | uio_oe << 16. The caller changes clk in one step and data in another.
#include <node_api.h>

#include "Vtt_um_gaurav5_5_gpihost.h"
#include "verilated.h"

static VerilatedContext context;
static Vtt_um_gaurav5_5_gpihost *chip = nullptr;

static napi_value Step(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4];
    uint32_t v[4] = {0, 0, 0, 0};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    for (size_t i = 0; i < argc; i++) {
        napi_get_value_uint32(env, args[i], &v[i]);
    }
    chip->ena = 1;
    chip->clk = v[0];
    chip->rst_n = v[1];
    chip->ui_in = v[2];
    chip->uio_in = v[3];
    chip->eval();
    napi_value out;
    napi_create_uint32(env, chip->uo_out | (chip->uio_out << 8) | (chip->uio_oe << 16), &out);
    return out;
}

static napi_value Init(napi_env env, napi_value exports) {
    context.randReset(2);  // registers and SRAM start random, as after power-on
    context.randSeed(1);
    chip = new Vtt_um_gaurav5_5_gpihost(&context);
    napi_value fn;
    napi_create_function(env, "step", NAPI_AUTO_LENGTH, Step, nullptr, &fn);
    napi_set_named_property(env, exports, "step", fn);
    return exports;
}

NAPI_MODULE(NODE_GYP_MODULE_NAME, Init)
