#ifndef CFC_BRIDGE_H
#define CFC_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

// Reset decoder state (stop threads, forget completed files).
void cfc_shutdown(void);

// Process one BGRA camera frame (see cfc_bridge.cpp for details).
// Returns 1 if a new file completed, 0 otherwise.
int cfc_process_bgra(const unsigned char* bgra,
                     int width,
                     int height,
                     int bytesPerRow,
                     const char* dataPath,
                     int mode,
                     char* outCompleted,
                     int outCompletedLen,
                     int* outDetected,
                     int* outStatus,
                     double* progress,
                     int* inoutProgressCount);

#ifdef __cplusplus
}
#endif

#endif // CFC_BRIDGE_H
