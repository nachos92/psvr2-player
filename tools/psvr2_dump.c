/*
 * psvr2_dump — raw dump of a single PSVR2 IN endpoint to a file.
 * Usage: psvr2_dump <interface> <endpoint hex> <seconds> <file>
 * Example: psvr2_dump 11 8c 3 /tmp/st.bin
 */
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>
#include <libusb.h>
#include "psvr2_usb_common.h"

int main(int argc, char **argv)
{
	if (argc != 5) {
		fprintf(stderr, "psvr2_dump <intf> <ep_hex> <seconds> <outfile>\n");
		return 2;
	}
	char *end = NULL;
	long intf_l = strtol(argv[1], &end, 10);
	if (end == argv[1] || *end != '\0' || intf_l < 0 || intf_l > 255) {
		fprintf(stderr, "invalid interface: %s\n", argv[1]);
		return 2;
	}
	long ep_l = strtol(argv[2], &end, 16);
	if (end == argv[2] || *end != '\0' || ep_l < 0 || ep_l > 0xff) {
		fprintf(stderr, "invalid endpoint hex: %s\n", argv[2]);
		return 2;
	}
	double seconds = strtod(argv[3], &end);
	if (end == argv[3] || *end != '\0' || seconds <= 0.0) {
		fprintf(stderr, "invalid duration: %s\n", argv[3]);
		return 2;
	}
	int intf = (int)intf_l;
	uint8_t ep = (uint8_t)(ep_l | LIBUSB_ENDPOINT_IN);

	int exit_code = 1;
	libusb_context *ctx = NULL;
	libusb_device_handle *dev = NULL;
	int claimed = 0;
	FILE *f = NULL;

	int ret = libusb_init(&ctx);
	if (ret < 0) {
		fprintf(stderr, "libusb_init: %s\n", libusb_error_name(ret));
		return 1;
	}
	dev = libusb_open_device_with_vid_pid(ctx, PSVR2_VID, PSVR2_PID);
	if (dev == NULL) {
		fprintf(stderr, "PSVR2 not found\n");
		goto cleanup;
	}
	if (libusb_claim_interface(dev, intf) != 0) {
		fprintf(stderr, "interface %d is busy\n", intf);
		goto cleanup;
	}
	claimed = 1;
	f = fopen(argv[4], "wb");
	if (f == NULL) {
		fprintf(stderr, "cannot open %s\n", argv[4]);
		goto cleanup;
	}

	static uint8_t buf[262144];
	long long total = 0;
	int packets = 0;
	double t0 = psvr2_now_s();
	while (psvr2_now_s() - t0 < seconds) {
		int transferred = 0;
		ret = libusb_bulk_transfer(dev, ep, buf, sizeof(buf), &transferred, 300);
		if (ret == LIBUSB_ERROR_TIMEOUT) {
			continue;
		}
		if (ret != 0) {
			fprintf(stderr, "read: %s\n", libusb_error_name(ret));
			break;
		}
		if (transferred > 0) {
			/* Transfer boundary marker: length goes to the companion stream */
			fprintf(stderr, "%d\n", transferred);
			if (fwrite(buf, 1, (size_t)transferred, f) != (size_t)transferred) {
				fprintf(stderr, "write error on %s\n", argv[4]);
				goto cleanup;
			}
			total += transferred;
			packets++;
		}
	}
	printf("%d transfers, %lld bytes\n", packets, total);
	exit_code = 0;

cleanup:
	if (f != NULL) fclose(f);
	if (claimed) libusb_release_interface(dev, intf);
	if (dev != NULL) libusb_close(dev);
	if (ctx != NULL) libusb_exit(ctx);
	return exit_code;
}
