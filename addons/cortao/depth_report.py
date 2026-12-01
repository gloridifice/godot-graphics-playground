"""Analyze the matched 'variance95 DIR depth [no-spatial]' replay (NumPy)."""
import csv
from pathlib import Path
import sys
import numpy as np
from variance import frames, H, W, N


def rg(folder, route, mode):
    return np.memmap(folder/f'{route}_{mode}.rg8',dtype='uint8',mode='r').reshape(N,H,W,2)


def budgets(codes):
    # RG8 output: G is samples/32. At the UNORM midpoint some drivers use 127.
    return np.rint(codes.astype('float32')*(32/255)).astype('uint8')


def report(folder):
    bands = budgets(rg(folder,'static',5)[0,:,:,1])
    masks = [bands==v for v in (32,16,8)]
    foreground = sum(np.count_nonzero(m) for m in masks)
    assert foreground==np.count_nonzero(bands) and all(m.any() for m in masks)
    # Both policies should select reciprocal budgets for exactly the same
    # surfaces, including on the moving replay, and spend nothing on sky.
    lookup = np.zeros(33,dtype='uint8'); lookup[[8,16,32]] = [32,16,8]
    counts = {5:0,6:0}; visible=0
    for x,y in zip(rg(folder,'moving',5),rg(folder,'moving',6)):
        a,b = budgets(x[:,:,1]),budgets(y[:,:,1]); np.testing.assert_array_equal(lookup[a],b)
        visible+=np.count_nonzero(a); counts[5]+=a.sum(); counts[6]+=b.sum()
    moving_budget={k:v/visible for k,v in counts.items()}
    writer = csv.writer(sys.stdout,lineterminator='\n')
    writer.writerow(['mode','channel','static_samples_per_surface','moving_samples_per_surface','near_fraction','mid_fraction','far_fraction',
                     'static_pixel_time_var','static_tile_mean_time_var','near_time_var','mid_time_var','far_time_var','static_rmse_to_b32','moving_rmse_to_b32'])
    for mode,fixed in [(0,8),(1,16),(2,32),(5,None),(6,None)]:
        static_budget=fixed if fixed else budgets(rg(folder,'static',mode)[0,:,:,1]).sum()/foreground
        for channel in ['AO','luminance']:
            mean=np.zeros((H,W)); m2=np.zeros_like(mean); tiles=[]
            rmse=[]
            for route in ['static','moving']:
                squared=[]
                for n,(a,b) in enumerate(zip(frames(folder,route,mode,channel),frames(folder,route,2,channel)),1):
                    if route=='static':
                        delta=a-mean; mean+=delta/n; m2+=delta*(a-mean)
                        tiles.append(a.reshape(H//8,8,W//8,8).mean(axis=(1,3)))
                    squared.append(np.square(a-b).mean(dtype=np.float64))
                rmse.append(np.sqrt(np.mean(squared)))
            var=m2/N
            writer.writerow([mode,channel,static_budget,moving_budget.get(mode,fixed),*[np.count_nonzero(m)/foreground for m in masks],
                             var.mean(),np.var(tiles,axis=0,dtype=np.float64).mean(),*[var[m].mean() for m in masks],*rmse])


if __name__=='__main__':
    report(Path(sys.argv[1]))
