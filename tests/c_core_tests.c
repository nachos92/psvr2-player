#include <assert.h>
#include <math.h>
#include <stdio.h>
#include "../player/cpsvr2.h"

int main(void)
{
	/* LUT validation */
	const float *lut = psvr2_distortion_lut();
	assert(lut != NULL);
	for (int i = 0; i < PSVR2_DISTORTION_LUT_LEN * 3; i++) {
		assert(isfinite(lut[i]));
	}
	assert(fabsf(lut[0] - 0.856803f) < 1e-5f);
	assert(fabsf(lut[(PSVR2_DISTORTION_LUT_LEN - 1) * 3 + 2] - 1.841771f) < 1e-5f);

	/* NULL pointer & disconnected-state safety */
	assert(psvr2_link_lost() == 1);
	assert(psvr2_connected() == 0);
	assert(psvr2_get_button() == 0);

	int prox = 99, ipd = 99;
	assert(psvr2_get_status(&prox, &ipd) == -1);
	assert(prox == 99 && ipd == 99);

	assert(psvr2_get_distortion_calibration(NULL) == -1);
	float calib[8] = {1, 2, 3, 4, 5, 6, 7, 8};
	assert(psvr2_get_distortion_calibration(calib) == -1);
	for (int i = 0; i < 8; i++) {
		assert(calib[i] == 0.0f);
	}

	assert(psvr2_get_pose(NULL, NULL) == 0);
	assert(psvr2_get_predicted_quat(0.01f, NULL) == 0);
	assert(psvr2_camera_get_frame(NULL, NULL) == 0);

	/* Idempotent stop without start */
	psvr2_camera_stop();
	psvr2_stop();

	printf("C core tests passed!\n");
	return 0;
}
