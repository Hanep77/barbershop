<?php

namespace App\Http\Controllers;

use App\Http\Controllers\Concerns\ResolvesOwnedBarbershop;
use App\Models\Barbershop;
use App\Models\BarbershopImage;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Storage;
use Illuminate\Support\Str;
use Throwable;

class BarbershopImageController extends Controller
{
    use ResolvesOwnedBarbershop;

    public function publicIndex(Barbershop $barbershop): JsonResponse
    {
        return response()->json([
            'images' => $barbershop->images()->orderByDesc('is_primary')->latest()->get(),
        ]);
    }

    public function index(Request $request): JsonResponse
    {
        $barbershop = $this->ownedBarbershop($request);

        if (! $barbershop) {
            return response()->json(['message' => 'Barbershop not found'], 404);
        }

        return response()->json([
            'images' => $barbershop->images()->orderByDesc('is_primary')->latest()->get(),
        ]);
    }

    public function store(Request $request): JsonResponse
    {
        $barbershop = $this->ownedBarbershop($request);

        if (! $barbershop) {
            return response()->json(['message' => 'Barbershop not found'], 404);
        }

        $validated = $request->validate([
            'image' => ['required', 'image', 'mimes:jpg,jpeg,png,webp', 'max:2048'],
        ]);

        $disk = config('filesystems.image_disk', 'public');
        $file = $validated['image'];
        $filename = Str::uuid7()->toString().'.'.$file->getClientOriginalExtension();
        $path = $file->storeAs("barbershops/{$barbershop->id}/gallery", $filename, $disk);

        try {
            $image = DB::transaction(function () use ($barbershop, $path, $disk) {
                $hasPrimary = $barbershop->images()->where('is_primary', true)->exists();

                return $barbershop->images()->create([
                    'image_url' => Storage::disk($disk)->url($path),
                    'is_primary' => ! $hasPrimary,
                ]);
            });
        } catch (Throwable $e) {
            Storage::disk($disk)->delete($path);

            throw $e;
        }

        return response()->json([
            'message' => 'Image uploaded successfully',
            'image' => $image,
        ], 201);
    }

    public function setPrimary(Request $request, BarbershopImage $image): JsonResponse
    {
        $barbershop = $this->ownedBarbershop($request);

        if (! $barbershop || $image->barbershop_id !== $barbershop->id) {
            return response()->json(['message' => 'Image not found'], 404);
        }

        DB::transaction(function () use ($barbershop, $image) {
            $barbershop->images()->update(['is_primary' => false]);
            $image->update(['is_primary' => true]);
        });

        return response()->json([
            'message' => 'Primary image updated successfully',
            'image' => $image->fresh(),
        ]);
    }

    public function destroy(Request $request, BarbershopImage $image): JsonResponse
    {
        $barbershop = $this->ownedBarbershop($request);

        if (! $barbershop || $image->barbershop_id !== $barbershop->id) {
            return response()->json(['message' => 'Image not found'], 404);
        }

        $disk = $this->diskForUrl($image->image_url, config('filesystems.image_disk', 'public'));
        $storagePath = $this->storagePath($image->image_url, $disk);

        DB::transaction(function () use ($barbershop, $image) {
            $wasPrimary = $image->is_primary;

            $image->delete();

            if ($wasPrimary) {
                $barbershop->images()->oldest()->first()?->update(['is_primary' => true]);
            }
        });

        if ($storagePath !== null) {
            Storage::disk($disk)->delete($storagePath);
        }

        return response()->json(['message' => 'Image deleted successfully']);
    }

    private function diskForUrl(string $url, string $default): string
    {
        $s3Url = rtrim((string) config('filesystems.disks.s3.url'), '/');

        if ($s3Url !== '' && str_starts_with($url, $s3Url.'/')) {
            return 's3';
        }

        if (str_contains($url, '/storage/')) {
            return 'public';
        }

        return $default;
    }

    private function storagePath(string $url, string $disk): ?string
    {
        $path = parse_url($url, PHP_URL_PATH);

        if (! is_string($path) || $path === '') {
            $path = $url;
        }

        $path = ltrim($path, '/');

        $bucket = config("filesystems.disks.{$disk}.bucket");

        if (is_string($bucket) && $bucket !== '' && str_starts_with($path, $bucket.'/')) {
            $path = substr($path, strlen($bucket) + 1);
        }

        if (str_contains($path, 'storage/')) {
            $path = Str::after($path, 'storage/');
        }

        return $path === '' ? null : $path;
    }
}
