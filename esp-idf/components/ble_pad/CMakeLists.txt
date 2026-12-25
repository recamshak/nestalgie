if(CONFIG_BT_NIMBLE_ENABLED)
    set(sources "ble_pad.c")
endif()

idf_component_register(
    SRCS ${sources}
    INCLUDE_DIRS "include"
    PRIV_REQUIRES bt esp_hid
)
