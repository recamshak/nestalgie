/*
 * Scans for a gamepad, pairs with it and connects to it. src/pad_model.zig decodes its reports.
 *
 * `pad_task` owns the connection. NimBLE reports the events of the link in its host task, and esp_hid delivers the
 * input reports in its event task.
 */
#include "ble_pad.h"

#include <stdlib.h>
#include <string.h>
#include "esp_check.h"
#include "esp_heap_caps.h"
#include "esp_hidh.h"
#include "esp_hidh_nimble.h"
#include "esp_log.h"
#include "esp_private/esp_hidh_private.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "host/ble_gap.h"
#include "host/ble_hs.h"
#include "host/ble_store.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"

/* NimBLE defines this function without declaring it in a header. */
void ble_store_config_init(void);

#define ADDRESS_FORMAT "%02x:%02x:%02x:%02x:%02x:%02x"
#define ADDRESS_ARGS(address) \
    (address).val[5], (address).val[4], (address).val[3], (address).val[2], (address).val[1], (address).val[0]

#define PAD_TASK_STACK_BYTES 6144
#define PAD_TASK_PRIORITY 1
/* Starting takes about 75 KB, and a connection a few more. NimBLE aborts instead of returning an error when some of its
 * allocations fail, which restarts the chip. */
#define REQUIRED_HEAP_BYTES (96 * 1024)
#define RETRY_TICKS pdMS_TO_TICKS(500)
#define DEVICE_RELEASE_TICKS pdMS_TO_TICKS(1000)

#define SCAN_INTERVAL BLE_GAP_SCAN_ITVL_MS(60)
#define SCAN_WINDOW BLE_GAP_SCAN_WIN_MS(30)

#define HID_SERVICE_UUID 0x1812
/* The advertisement cuts the name off here. The other models of the series share it. */
#define PAD_NAME_PREFIX "8BitDo Ultimate "

static const char *TAG = "ble_pad";

static const ble_pad_callbacks_t *s_callbacks;
/* Holds the address of the pad that ended the scan. */
static QueueHandle_t s_found_pad_queue;
static SemaphoreHandle_t s_link_lost_semaphore;
/* Makes esp_hid stop waiting for the current step of `esp_hidh_dev_open`. */
static ble_hs_reset_fn *s_end_esp_hid_wait;
static struct ble_gap_event_listener s_link_listener;
/* The last pad that was paired and turned out to be unsupported. */
static ble_addr_t s_unsupported_pad;

static bool is_bonded(const ble_addr_t *address)
{
    const struct ble_store_key_sec key = {.peer_addr = *address};
    struct ble_store_value_sec bond;
    return ble_store_read_peer_sec(&key, &bond) == 0;
}

static bool has_hid_service(const struct ble_hs_adv_fields *fields)
{
    for (int i = 0; i < fields->num_uuids16; i++) {
        if (ble_uuid_u16(&fields->uuids16[i].u) == HID_SERVICE_UUID) {
            return true;
        }
    }
    return false;
}

static bool has_pad_name(const struct ble_hs_adv_fields *fields)
{
    const size_t prefix_length = strlen(PAD_NAME_PREFIX);
    return fields->name_len >= prefix_length && memcmp(fields->name, PAD_NAME_PREFIX, prefix_length) == 0;
}

/* A pad that reconnects to another host is not discoverable, and must not be paired. */
static bool is_wanted(const struct ble_gap_disc_desc *advertisement)
{
    const bool connectable = advertisement->event_type == BLE_HCI_ADV_RPT_EVTYPE_ADV_IND ||
                             advertisement->event_type == BLE_HCI_ADV_RPT_EVTYPE_DIR_IND;
    if (!connectable || ble_addr_cmp(&advertisement->addr, &s_unsupported_pad) == 0) {
        return false;
    }
    if (is_bonded(&advertisement->addr)) {
        return true;
    }
    struct ble_hs_adv_fields fields;
    if (ble_hs_adv_parse_fields(&fields, advertisement->data, advertisement->length_data) != 0) {
        return false;
    }
    const bool in_pairing_mode = (fields.flags & BLE_HS_ADV_F_DISC_GEN) != 0;
    if (!in_pairing_mode || !has_hid_service(&fields)) {
        return false;
    }
    if (!has_pad_name(&fields)) {
        ESP_LOGI(TAG, "ignoring the HID device '%.*s' at " ADDRESS_FORMAT, fields.name_len, (const char *)fields.name,
                 ADDRESS_ARGS(advertisement->addr));
        return false;
    }
    return true;
}

static int on_scan_event(struct ble_gap_event *event, void *arg)
{
    if (event->type == BLE_GAP_EVENT_DISC && is_wanted(&event->disc) && ble_gap_disc_cancel() == 0) {
        ESP_LOGI(TAG, "found " ADDRESS_FORMAT " at %d dBm", ADDRESS_ARGS(event->disc.addr), event->disc.rssi);
        xQueueSend(s_found_pad_queue, &event->disc.addr, 0);
    }
    return 0;
}

static void start_scan(void)
{
    const struct ble_gap_disc_params params = {
        .itvl = SCAN_INTERVAL,
        .window = SCAN_WINDOW,
        .passive = 1,
        .filter_duplicates = 1,
    };
    const int error = ble_gap_disc(BLE_OWN_ADDR_PUBLIC, BLE_HS_FOREVER, &params, on_scan_event, NULL);
    if (error != 0) {
        ESP_LOGW(TAG, "cannot scan: NimBLE error %d", error);
    }
}

/* Starts the scan again if a reset of the Bluetooth controller ends it. */
static ble_addr_t wait_for_pad(void)
{
    ble_addr_t address;
    xQueueReset(s_found_pad_queue);
    do {
        if (ble_hs_synced() && !ble_gap_disc_active()) {
            start_scan();
        }
    } while (!xQueueReceive(s_found_pad_queue, &address, RETRY_TICKS));
    return address;
}

static int on_link_event(struct ble_gap_event *event, void *arg)
{
    static bool connection_reported = false;
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        connection_reported = event->connect.status == 0;
        break;
    case BLE_GAP_EVENT_CONN_UPDATE: {
        struct ble_gap_conn_desc link;
        if (ble_gap_conn_find(event->conn_update.conn_handle, &link) == 0) {
            ESP_LOGI(TAG, "connection interval %d us, supervision timeout %d ms",
                     link.conn_itvl * BLE_HCI_CONN_ITVL, link.supervision_timeout * 10);
        }
        break;
    }
    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(TAG, "link lost: NimBLE error 0x%x", event->disconnect.reason);
        /* NimBLE reports a connection only after both sides exchanged their features. If the link is lost before that,
         * `esp_hidh_dev_open` waits forever. Once the wait ends, the device opens without a vendor ID. */
        if (!connection_reported) {
            s_end_esp_hid_wait(event->disconnect.reason);
        }
        connection_reported = false;
        xSemaphoreGive(s_link_lost_semaphore);
        break;
    default:
        break;
    }
    return 0;
}

static void on_hid_event(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    const esp_hidh_event_data_t *event = data;
    if (id == ESP_HIDH_INPUT_EVENT) {
        s_callbacks->report(event->input.data, event->input.length);
    }
}

/* The semaphore only shortens the wait, because the link may already be lost while esp_hid still opens the device. */
static void wait_for_link_loss(const ble_addr_t *address)
{
    while (ble_gap_conn_find_by_addr(address, NULL) == 0) {
        xSemaphoreTake(s_link_lost_semaphore, RETRY_TICKS);
    }
}

/* esp_hid frees the device after delivering its last report. It does not if the link was lost while it opened the
 * device, and then refuses to open the same address again. */
static void release_device(esp_hidh_dev_t *device)
{
    const TickType_t start = xTaskGetTickCount();
    while (esp_hidh_dev_exists(device)) {
        if (xTaskGetTickCount() - start > DEVICE_RELEASE_TICKS) {
            esp_hidh_dev_free_inner(device);
            return;
        }
        vTaskDelay(1);
    }
}

static bool is_paired(const ble_addr_t *address)
{
    struct ble_gap_conn_desc link;
    return ble_gap_conn_find_by_addr(address, &link) == 0 && link.sec_state.encrypted && link.sec_state.bonded;
}

static bool has_input_report(esp_hidh_dev_t *device)
{
    size_t count;
    esp_hid_report_item_t *reports;
    if (esp_hidh_dev_reports_get(device, &count, &reports) != ESP_OK) {
        return false;
    }
    bool found = false;
    for (size_t i = 0; i < count; i++) {
        found |= reports[i].report_type == ESP_HID_REPORT_TYPE_INPUT;
    }
    free(reports);
    return found;
}

static void reject_unsupported(esp_hidh_dev_t *device, const ble_addr_t *address)
{
    s_unsupported_pad = *address;
    /* Also disconnects the pad. */
    const int error = ble_gap_unpair(address);
    if (error != 0) {
        ESP_LOGW(TAG, "cannot remove the bond: NimBLE error %d", error);
        esp_hidh_dev_close(device);
    }
}

static void use_device(esp_hidh_dev_t *device, const ble_addr_t *address)
{
    const uint16_t vendor_id = esp_hidh_dev_vendor_id_get(device);
    const uint16_t product_id = esp_hidh_dev_product_id_get(device);
    /* esp_hid also opens a device whose pairing or discovery failed. */
    if (vendor_id == 0 || !is_paired(address) || !has_input_report(device)) {
        ESP_LOGW(TAG, "cannot open the pad, trying again");
        esp_hidh_dev_close(device);
    } else if (s_callbacks->connected(vendor_id, product_id)) {
        ESP_LOGI(TAG, "connected");
        wait_for_link_loss(address);
        s_callbacks->disconnected();
    } else {
        ESP_LOGW(TAG, "ignoring the unsupported pad with vendor ID %04x and product ID %04x", vendor_id, product_id);
        reject_unsupported(device, address);
    }
}

static void run_connection(ble_addr_t address)
{
    esp_hidh_dev_t *device = esp_hidh_dev_open(address.val, ESP_HID_TRANSPORT_BLE, address.type);
    if (device == NULL) {
        return;
    }
    use_device(device, &address);
    wait_for_link_loss(&address);
    release_device(device);
}

static void pad_task(void *arg)
{
    while (true) {
        run_connection(wait_for_pad());
    }
}

static void host_task(void *arg)
{
    nimble_port_run();
}

/* The pad supports neither LE Secure Connections nor protection against an attacker during the pairing. */
static void configure_pairing(void)
{
    ble_hs_cfg.sm_io_cap = BLE_HS_IO_NO_INPUT_OUTPUT;
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 0;
    ble_hs_cfg.sm_sc = 0;
    ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ENC;
    ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC;
    /* Removes the oldest bond when a new one does not fit. */
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;
    ble_store_config_init();
}

esp_err_t ble_pad_start(const ble_pad_callbacks_t *callbacks)
{
    /* NimBLE logs every GATT operation at the info level, whatever its own verbosity option. */
    esp_log_level_set("NimBLE", ESP_LOG_WARN);
    s_callbacks = callbacks;
    ESP_RETURN_ON_FALSE(heap_caps_get_free_size(MALLOC_CAP_INTERNAL) >= REQUIRED_HEAP_BYTES, ESP_ERR_NO_MEM, TAG,
                        "less than %d bytes of internal heap free", REQUIRED_HEAP_BYTES);
    s_found_pad_queue = xQueueCreate(1, sizeof(ble_addr_t));
    s_link_lost_semaphore = xSemaphoreCreateBinary();
    ESP_RETURN_ON_FALSE(s_found_pad_queue && s_link_lost_semaphore, ESP_ERR_NO_MEM, TAG, "cannot create the queues");

    ESP_RETURN_ON_ERROR(nimble_port_init(), TAG, "cannot start the Bluetooth controller");
    const esp_hidh_config_t hid_config = {.callback = on_hid_event};
    ESP_RETURN_ON_ERROR(esp_hidh_init(&hid_config), TAG, "cannot start the HID host");
    /* As the reset callback, it would also run while nothing waits, and the next wait would then end at once. A reset
     * reports the loss of the link like any other. */
    s_end_esp_hid_wait = ble_hs_cfg.reset_cb;
    ble_hs_cfg.reset_cb = NULL;
    /* `esp_hidh_init` sets its own pairing options. */
    configure_pairing();
    ESP_RETURN_ON_FALSE(ble_gap_event_listener_register(&s_link_listener, on_link_event, NULL) == 0, ESP_FAIL, TAG,
                        "cannot listen to the link");
    ESP_RETURN_ON_ERROR(esp_nimble_enable(host_task), TAG, "cannot start the NimBLE host");
    ESP_RETURN_ON_FALSE(xTaskCreatePinnedToCore(pad_task, "ble_pad", PAD_TASK_STACK_BYTES, NULL, PAD_TASK_PRIORITY,
                                                NULL, CONFIG_BT_NIMBLE_PINNED_TO_CORE) == pdPASS,
                        ESP_ERR_NO_MEM, TAG, "cannot start the pad task");
    return ESP_OK;
}
