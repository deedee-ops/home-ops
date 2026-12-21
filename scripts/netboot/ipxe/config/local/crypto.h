/* TLS 1.2 minimum (upstream default: 1.1); 1.3 stays the maximum */
#undef TLS_VERSION_MIN
#define TLS_VERSION_MIN TLS_VERSION_TLS_1_2
