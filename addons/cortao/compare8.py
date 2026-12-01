"""Compare flicker for variance95 DIR b8 [no-spatial]. Optional second path:
variance95 capture with B32 from the same scene, pose/seed sequence and filters.
"""
import csv
from pathlib import Path
import sys
import numpy as np
from variance import frames, H, W, N


def measure(folder, mode, channel, reference):
    # For a fixed camera, tile-mean time variance measures coherent flicker,
    # whereas mean per-pixel time variance also counts uncorrelated grain.
    mean = np.zeros((H,W))
    m2 = np.zeros_like(mean)
    tiles = []
    for n, frame in enumerate(frames(folder,'static',mode,channel),1):
        delta = frame-mean
        mean += delta/n
        m2 += delta*(frame-mean)
        tiles.append(frame.reshape(H//8,8,W//8,8).mean(axis=(1,3)))
    row = [mode,channel,m2.mean()/N,np.var(tiles,axis=0,dtype=np.float64).mean()]
    for route in ['static','moving']:
        if reference:
            errors = [np.square(a-b).mean(dtype=np.float64) for a,b in zip(
                frames(folder,route,mode,channel),frames(reference,route,2,channel))]
            row.append(np.sqrt(np.mean(errors)))
        else:
            row.append('')
    return row


if __name__=='__main__':
    writer = csv.writer(sys.stdout,lineterminator='\n')
    writer.writerow(['mode','channel','static_pixel_time_var','static_tile_mean_time_var','static_rmse_to_b32','moving_rmse_to_b32'])
    for mode in [0,3]:
        for channel in ['AO','luminance']:
            writer.writerow(measure(Path(sys.argv[1]),mode,channel,Path(sys.argv[2]) if len(sys.argv)>2 else None))
