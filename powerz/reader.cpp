// POWER-Z KM003C. One helper holds exactly one manually selected USB attachment.
#include "km003c.hpp"
#include "libusb.h"
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <string>

namespace {
struct EndpointPair {
    int interface = -1;
    uint8_t in = 0, out = 0;
};

// On macOS the libusb session changes on unplug. Port alone cannot identify
// a replacement meter. Enumeration does not claim interfaces or read serials.
std::string portName(libusb_device *device) {
    std::string name = std::to_string(libusb_get_bus_number(device));
    uint8_t path[8]{};
    const int n = libusb_get_port_numbers(device, path, sizeof(path));
    if (n <= 0) return name + "-" + std::to_string(libusb_get_device_address(device));
    for (int k = 0; k < n; ++k) name += "." + std::to_string(path[k]);
    return name;
}

bool findEndpoints(libusb_device *device, EndpointPair &pair) {
    libusb_config_descriptor *config = nullptr;
    if (libusb_get_active_config_descriptor(device, &config) != 0) return false;
    for (int i = 0; i < config->bNumInterfaces; ++i) {
        const auto &iface = config->interface[i];
        for (int j = 0; j < iface.num_altsetting; ++j) {
            const auto &desc = iface.altsetting[j];
            // Do not detach any driver or take over the CDC / HID interfaces.
            if (desc.bInterfaceClass != LIBUSB_CLASS_VENDOR_SPEC || desc.bAlternateSetting != 0) continue;
            EndpointPair candidate;
            candidate.interface = desc.bInterfaceNumber;
            for (int k = 0; k < desc.bNumEndpoints; ++k) {
                const auto &ep = desc.endpoint[k];
                if ((ep.bmAttributes & LIBUSB_TRANSFER_TYPE_MASK) != LIBUSB_TRANSFER_TYPE_BULK) continue;
                if (ep.bEndpointAddress & LIBUSB_ENDPOINT_IN) candidate.in = ep.bEndpointAddress;
                else candidate.out = ep.bEndpointAddress;
            }
            if (candidate.in && candidate.out) {
                pair = candidate;
                libusb_free_config_descriptor(config);
                return true;
            }
        }
    }
    libusb_free_config_descriptor(config);
    return false;
}

const char *errorName(int code) {
    switch (code) {
        case LIBUSB_ERROR_ACCESS: return "!access";
        case LIBUSB_ERROR_BUSY: return "!busy";
        case LIBUSB_ERROR_NO_DEVICE: return "!offline";
        case LIBUSB_ERROR_TIMEOUT: return "!timeout";
        default: return "!io";
    }
}

void reply(const char *text) {
    std::fputs(text, stdout);
    std::putchar(0);
    std::fflush(stdout);
}

bool readADC(libusb_device_handle *handle, const EndpointPair &pair) {
    uint8_t send[sizeof(km003c::request)];
    std::copy_n(km003c::request, sizeof(send), send);
    uint8_t replyBytes[64]{};
    int count = 0;
    int status = libusb_bulk_transfer(handle, pair.out, send, sizeof(send), &count, 300);
    if (status != 0 || count != int(sizeof(send))) {
        reply(errorName(status));
        return false;
    }
    status = libusb_bulk_transfer(handle, pair.in, replyBytes, sizeof(replyBytes), &count, 300);
    if (status != 0) {
        reply(errorName(status));
        return false;
    }
    km003c::Reading row{};
    if (!km003c::parse(replyBytes, count, row)) {
        reply("!frame");
        return false;
    }
    std::printf("%d %d %d %d", row.microvolts, row.microamps, row.averageMicrovolts, row.averageMicroamps);
    reply("");
    return true;
}

// One response per B, just like the phone helper. EOF releases the interface
// if the parent application exits. A failed transfer invalidates this pipe.
void serve(libusb_device *device) {
    if (std::getchar() != 'B') return;
    EndpointPair pair;
    if (!device) return reply("!offline");
    if (!findEndpoints(device, pair)) return reply("!interface");
    libusb_device_handle *handle = nullptr;
    int status = libusb_open(device, &handle);
    if (status) return reply(errorName(status));
    status = libusb_claim_interface(handle, pair.interface);
    if (status) {
        reply(errorName(status));
    } else {
        while (readADC(handle, pair) && std::getchar() == 'B') {}
        libusb_release_interface(handle, pair.interface);
    }
    libusb_close(handle);
}
}

int main(int argc, char **argv) {
    const bool list = argc == 2 && !std::strcmp(argv[1], "devices");
    const bool stream = argc == 3 && !std::strcmp(argv[1], "stream");
    if (!list && !stream) return 2;
    libusb_context *context = nullptr;
    if (libusb_init_context(&context, nullptr, 0) != 0) return 3;
    libusb_device **devices = nullptr;
    const auto n = libusb_get_device_list(context, &devices);
    libusb_device *target = nullptr;
    for (ssize_t i = 0; i < n; ++i) {
        auto device = devices[i];
        libusb_device_descriptor desc{};
        if (libusb_get_device_descriptor(device, &desc) || desc.idVendor != km003c::vendor ||
            desc.idProduct != km003c::product) continue;
        const auto session = libusb_get_session_data(device);
        if (!session) continue;
        const auto port = portName(device);
        const auto key = std::to_string(session);
        if (list) std::printf("%s\t%s\n", key.c_str(), port.c_str());
        else if (key == argv[2]) target = device;
    }
    if (stream && n >= 0) serve(target);
    if (devices) libusb_free_device_list(devices, 1);
    libusb_exit(context);
    return n < 0 ? 4 : 0;
}
