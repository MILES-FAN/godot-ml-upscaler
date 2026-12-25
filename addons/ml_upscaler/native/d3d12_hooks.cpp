// SPDX-License-Identifier: MIT
// The way into stock Godot on Direct3D 12, where there are no layers: five functions of the command list are replaced in
// this process. Their table belongs to Direct3D, so it is reached through a list made here for the purpose.
#include "ml_upscaler.h"

#define CINTERFACE // the tables of functions by name
#define COBJMACROS
#include <initguid.h>
#include <d3d12.h>
#include <string.h>

typedef ID3D12GraphicsCommandList List;
static ID3D12GraphicsCommandListVtbl g_real; // only the five
static ID3D12Device *g_device = nullptr;
static ID3D12CommandQueue *g_queue = nullptr;
static SRWLOCK g_hook_lock = SRWLOCK_INIT;
static bool g_hooked = false;

// What the engine has set in the list this thread records. It remembers that itself and does not set it again, so all
// the upscaler changes has to be put back.
static thread_local struct {
	List *list;
	ID3D12DescriptorHeap *heaps[2];
	UINT heap_count;
	ID3D12RootSignature *signature;
	ID3D12PipelineState *pipeline;
	uint32_t job; // 0 = the marker was not the last push constant
	bool nested;
} t;

// The upscaler's own calls come through the hooks too, and Direct3D's debug layer makes further ones on lists of its own.
struct Nested {
	const bool before = t.nested;
	Nested() { t.nested = true; }
	~Nested() { t.nested = before; }
};

static bool from_engine(List *list) {
	if (t.nested) {
		return false;
	}
	if (t.list != list) {
		t = {};
		t.list = list;
	}
	return true;
}

static void STDMETHODCALLTYPE hook_heaps(List *list, UINT count, ID3D12DescriptorHeap *const *heaps) {
	if (from_engine(list)) {
		t.heap_count = count <= 2 ? count : 0;
		for (UINT i = 0; i < t.heap_count; i++) {
			t.heaps[i] = heaps[i];
		}
	}
	Nested nested;
	g_real.SetDescriptorHeaps(list, count, heaps);
}
static void STDMETHODCALLTYPE hook_signature(List *list, ID3D12RootSignature *signature) {
	if (from_engine(list)) {
		t.signature = signature;
	}
	Nested nested;
	g_real.SetComputeRootSignature(list, signature);
}
static void STDMETHODCALLTYPE hook_pipeline(List *list, ID3D12PipelineState *pipeline) {
	if (from_engine(list)) {
		t.pipeline = pipeline;
	}
	Nested nested;
	g_real.SetPipelineState(list, pipeline);
}
static void STDMETHODCALLTYPE hook_constants(List *list, UINT parameter, UINT count, const void *values, UINT offset) {
	if (from_engine(list) && parameter == 0) { // push constants; the engine puts the size of the dispatch into another one
		t.job = offset == 0 && count >= 5 && memcmp(values, MARKER, sizeof(MARKER)) == 0 ? ((const uint32_t *)values)[4] : 0;
	}
	Nested nested;
	g_real.SetComputeRoot32BitConstants(list, parameter, count, values, offset);
}
static void STDMETHODCALLTYPE hook_dispatch(List *list, UINT x, UINT y, UINT z) {
	const uint32_t job = from_engine(list) ? t.job : 0;
	t.job = t.nested ? t.job : 0;
	Nested nested;
	if (job && t.heap_count && t.signature && t.pipeline) {
		const bool done = backend_run(job, list);
		g_real.SetDescriptorHeaps(list, t.heap_count, t.heaps);
		g_real.SetComputeRootSignature(list, t.signature);
		g_real.SetPipelineState(list, t.pipeline);
		if (done) {
			return;
		}
	}
	g_real.Dispatch(list, x, y, z); // of a marker: its own shader is a plain upscale
}

template <typename F>
static bool replace(F &slot, F &real, F hook) {
	DWORD before;
	if (!VirtualProtect(&slot, sizeof(slot), PAGE_READWRITE, &before)) {
		set_error("cannot hook the command list, Windows error %lu", GetLastError());
		return false;
	}
	real = slot; // first: other threads may call the hook at once
	InterlockedExchangePointer((void **)&slot, (void *)hook);
	VirtualProtect(&slot, sizeof(slot), before, &before);
	return true;
}

static bool hook() {
	ID3D12CommandAllocator *allocator = nullptr;
	List *list = nullptr;
	HRESULT r = ID3D12Device_CreateCommandAllocator(g_device, D3D12_COMMAND_LIST_TYPE_DIRECT, IID_ID3D12CommandAllocator, (void **)&allocator);
	if (SUCCEEDED(r)) {
		r = ID3D12Device_CreateCommandList(g_device, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, nullptr, IID_ID3D12GraphicsCommandList, (void **)&list);
	}
	bool ok = false;
	if (SUCCEEDED(r)) {
		// The hooks stay to the end of the process, so this DLL has to as well.
		HMODULE self = nullptr, owner = nullptr;
		GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN, (LPCWSTR)&g_real, &self);
		ID3D12GraphicsCommandListVtbl *table = list->lpVtbl;
		wchar_t name[MAX_PATH] = L"?";
		GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCWSTR)table->Dispatch, &owner);
		GetModuleFileNameW(owner, name, MAX_PATH);
		ok = self && replace(table->SetDescriptorHeaps, g_real.SetDescriptorHeaps, &hook_heaps) &&
				replace(table->SetComputeRootSignature, g_real.SetComputeRootSignature, &hook_signature) &&
				replace(table->SetPipelineState, g_real.SetPipelineState, &hook_pipeline) &&
				replace(table->SetComputeRoot32BitConstants, g_real.SetComputeRoot32BitConstants, &hook_constants) &&
				replace(table->Dispatch, g_real.Dispatch, &hook_dispatch);
		report("Direct3D 12, command list of %ls\n", name); // an overlay or a capture tool shows here
		ID3D12GraphicsCommandList_Close(list);
		ID3D12GraphicsCommandList_Release(list);
	} else {
		set_error("no Direct3D command list, error 0x%08lx", r);
	}
	if (allocator) {
		ID3D12CommandAllocator_Release(allocator);
	}
	return ok;
}

bool d3d12_hook(void *device, void *queue) {
	AcquireSRWLockExclusive(&g_hook_lock);
	static bool tried = false;
	if (!tried && device && queue) {
		tried = true;
		g_device = (ID3D12Device *)device;
		g_queue = (ID3D12CommandQueue *)queue;
		g_hooked = hook();
	}
	const bool ok = g_hooked;
	ReleaseSRWLockExclusive(&g_hook_lock);
	return ok;
}

void d3d12_wait_idle() {
	ID3D12Fence *fence = nullptr;
	if (g_queue && SUCCEEDED(ID3D12Device_CreateFence(g_device, 0, D3D12_FENCE_FLAG_NONE, IID_ID3D12Fence, (void **)&fence))) {
		if (SUCCEEDED(ID3D12CommandQueue_Signal(g_queue, fence, 1))) {
			ID3D12Fence_SetEventOnCompletion(fence, 1, nullptr); // no event: waits here
		}
		ID3D12Fence_Release(fence);
	}
}
