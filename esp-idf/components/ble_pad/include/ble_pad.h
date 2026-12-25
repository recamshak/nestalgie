#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "esp_err.h"

/* Every callback runs in a Bluetooth task. `connected` and `disconnected` run in the same one. */
typedef struct {
    /* Returns false for an unsupported pad, which is then disconnected without a call to `disconnected`. */
    bool (*connected)(uint16_t vendor_id, uint16_t product_id);
    /* `report` excludes the report ID. */
    void (*report)(const uint8_t *report, size_t length);
    void (*disconnected)(void);
} ble_pad_callbacks_t;

/* Keeps one BLE HID gamepad connected from then on. The NVS partition must be initialized. The event task of esp_hid
 * gets the priority of the calling task and runs on either core. */
esp_err_t ble_pad_start(const ble_pad_callbacks_t *callbacks);
