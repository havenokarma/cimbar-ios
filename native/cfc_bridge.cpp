// C bridge around cfc's MultiThreadedDecoder for iOS.
// Replaces the Android JNI glue (cfc-cpp/jni.cpp): the Swift layer passes raw
// BGRA camera pixels and receives transfer status / progress / filenames.
#include "MultiThreadedDecoder.h"

#include <opencv2/core/core.hpp>
#include <opencv2/imgproc/imgproc.hpp>

#include <cstring>
#include <memory>
#include <mutex>
#include <set>
#include <string>

namespace {
	std::shared_ptr<MultiThreadedDecoder> _proc;
	std::mutex _mutex;
	std::set<std::string> _completed;

	unsigned _calls = 0;
	int _transferStatus = 0;
	clock_t _frameDecodeSnapshot = 0;
	clock_t _frameSuccessSnapshot = 0;
}

extern "C" {

// Reset all decoder state (called when the view goes away / app backgrounds).
void cfc_shutdown(void)
{
	std::lock_guard<std::mutex> lock(_mutex);
	if (_proc)
		_proc->stop();
	_proc = nullptr;
	_completed.clear();
	_calls = 0;
	_transferStatus = 0;
	_frameDecodeSnapshot = 0;
	_frameSuccessSnapshot = 0;
}

// Process one camera frame.
//   bgra:      pointer to width*height*4 bytes, row stride = bytesPerRow
//   dataPath:  directory where completed files are written (must exist)
//   mode:      0 = autodetect, or 4 / 66 / 67 / 68
//
// Outputs:
//   outCompleted:  empty or name of a newly completed file inside dataPath
//   outDetected:   detected mode (0 if none yet)
//   outStatus:     transfer status: 0 = idle, 1 = partial decode, 2 = full frame decode
//   progress:      array of progress doubles (0..1), count in *inoutProgressCount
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
                     int* inoutProgressCount)
{
	if (outCompleted && outCompletedLen > 0)
		outCompleted[0] = '\0';
	if (outDetected)
		*outDetected = 0;
	if (outStatus)
		*outStatus = 0;

	if (!bgra || width <= 0 || height <= 0 || bytesPerRow < width * 4 || !dataPath)
		return 0;

	++_calls;

	std::shared_ptr<MultiThreadedDecoder> proc;
	bool fresh = false;
	{
		std::lock_guard<std::mutex> lock(_mutex);
		if (!_proc or !_proc->set_mode(mode))
		{
			if (_proc)
				_proc->stop();
			_proc = std::make_shared<MultiThreadedDecoder>(dataPath, mode);
			fresh = true;
		}
		proc = _proc;
	}
	(void)fresh;

	// wrap the camera buffer (BGRA) without copying, convert to RGBA as cfc expects
	cv::Mat wrapped(height, width, CV_8UC4, const_cast<unsigned char*>(bgra), (size_t)bytesPerRow);
	cv::Mat rgba;
	cv::cvtColor(wrapped, rgba, cv::COLOR_BGRA2RGBA);

	proc->add(rgba);

	if ((_calls & 31) == 1)
	{
		clock_t decodeSnapshot = proc->decoded;
		clock_t perfectSnapshot = proc->perfect;
		_transferStatus = perfectSnapshot > _frameSuccessSnapshot; // partial decode
		_transferStatus += (decodeSnapshot > _frameDecodeSnapshot); // full frame decode
		_frameDecodeSnapshot = decodeSnapshot;
		_frameSuccessSnapshot = perfectSnapshot;
	}

	int detected = proc->detected_mode();
	if (outDetected)
		*outDetected = detected;
	if (outStatus)
		*outStatus = _transferStatus;

	if (progress && inoutProgressCount)
	{
		std::vector<double> p = proc->get_progress();
		int n = (int)p.size();
		if (n > *inoutProgressCount)
			n = *inoutProgressCount;
		for (int i = 0; i < n; ++i)
			progress[i] = p[i];
		*inoutProgressCount = n;
	}

	std::string completed;
	std::vector<std::string> all = proc->get_done();
	{
		std::lock_guard<std::mutex> lock(_mutex);
		for (std::string& s : all)
		{
			if (_completed.find(s) == _completed.end())
			{
				_completed.insert(s);
				completed = s;
				break;
			}
		}
	}

	if (!completed.empty() && outCompleted && outCompletedLen > 0)
	{
		size_t n = completed.size();
		if (n >= (size_t)outCompletedLen)
			n = (size_t)outCompletedLen - 1;
		std::memcpy(outCompleted, completed.data(), n);
		outCompleted[n] = '\0';
		return 1;
	}
	return 0;
}

} // extern "C"
