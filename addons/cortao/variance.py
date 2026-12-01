"""Paired 95%-history replay from benchmark.gd -- variance95 DIR (NumPy)."""
import csv
from pathlib import Path
import sys
import numpy as np

N, H, W = 64, 1080, 1920
s = np.arange(256, dtype=np.float32) / 255
linear = np.where(s <= .04045, s/12.92, ((s+.055)/1.055)**2.4)


def frames(folder, route, mode, channel):
    rgb = channel == 'luminance'
    path = folder / f'{route}_{mode}.{"rgb" if rgb else "rg8"}'
    data = np.memmap(path, mode='r', dtype='uint8').reshape(N,H,W,3 if rgb else 2)
    for frame in data:
        if rgb:
            yield .2126*linear[frame[:,:,0]] + .7152*linear[frame[:,:,1]] + .0722*linear[frame[:,:,2]]
        else:
            yield frame[:,:,0].astype(np.float32)/255


def compare(folder, route, channel):
    spatial = np.zeros(2)
    means = np.zeros((2,H,W))
    m2 = np.zeros_like(means)
    difference = np.zeros(3)
    for n, pair in enumerate(zip(frames(folder,route,2,channel),frames(folder,route,3,channel)),1):
        for k, a in enumerate(pair):
            spatial[k] += a.var(dtype=np.float64)
            if route=='static':
                delta = a-means[k]
                means[k] += delta/n
                m2[k] += delta*(a-means[k])
        d = pair[1]-pair[0]
        difference += [d.var(dtype=np.float64), d.mean(dtype=np.float64), (d*d).mean(dtype=np.float64)]
    # Population moments over the 64-member deterministic cycle, not independent trials.
    temporal = m2.mean(axis=(1,2))/N if route=='static' else ['', '']
    dv, bias, mse = difference/N
    return [route,channel,*list(spatial/N),*temporal,dv,bias,np.sqrt(mse)]


if __name__=='__main__':
    writer = csv.writer(sys.stdout,lineterminator='\n')
    writer.writerow(['route','channel','b32_spatial_var','ring_spatial_var','b32_time_var','ring_time_var',
                     'paired_spatial_var','ring_minus_b32_mean','paired_rmse'])
    for route in ['static','moving']:
        for channel in ['AO','luminance']:
            writer.writerow(compare(Path(sys.argv[1]),route,channel))
