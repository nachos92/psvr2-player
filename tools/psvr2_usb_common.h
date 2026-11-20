#ifndef PSVR2_USB_COMMON_H
#define PSVR2_USB_COMMON_H

#include <libusb.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#define PSVR2_VID 0x054C
#define PSVR2_PID 0x0CDE

#pragma pack(push, 1)
struct psvr2_ctrl_payload {
	uint8_t report_id;
	uint8_t zero;
	uint16_t subcmd;
	uint16_t length;
	uint16_t zero2;
	uint8_t data[504];
};
#pragma pack(pop)

static inline double psvr2_now_s(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static inline int psvr2_send_cmd(libusb_device_handle *dev, uint8_t report_id,
                                 const uint8_t *data, uint16_t len)
{
	struct psvr2_ctrl_payload p;
	if ((data == NULL && len > 0) || len > sizeof(p.data)) {
		return LIBUSB_ERROR_INVALID_PARAM;
	}
	memset(&p, 0, sizeof(p));
	p.report_id = report_id;
	p.subcmd = 1;
	p.length = len;
	if (len > 0) {
		memcpy(p.data, data, len);
	}
	int ret = libusb_control_transfer(dev, 0x42, 0x09, 0, 0,
	                                  (unsigned char *)&p, (uint16_t)(len + 8), 2000);
	return ret < 0 ? ret : 0;
}

#endif
