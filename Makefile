PY = .venv/bin/python
.PHONY: demo test
demo: build/hello .venv/ready
	$(PY) macmony.py build/hello '你好，Macmony'

.venv/ready: requirements.txt
	python3 -m venv .venv
	$(PY) -m pip install -r requirements.txt
	touch $@

build/hello.o: hello.S
	mkdir -p build
	clang --target=aarch64-linux-ohos -c $< -o $@

build/hello: build/hello.o
	ld.lld -static $< -o $@

build/dynamic: build/hello.o
	ld.lld -pie --dynamic-linker /lib/ld-musl-aarch64.so.1 $< -o $@

ifeq ($(shell uname -s),Darwin)
build/phone-layout-test: App/PhoneLayout.swift Tests/PhoneLayoutTests.swift
	mkdir -p build
	swiftc $^ -o $@

build/mac-keys-test: App/MacKeys.swift Tests/MacKeysTests.swift
	mkdir -p build
	swiftc $^ -o $@

build/volume-test: App/Volume.swift Tests/VolumeTests.swift
	mkdir -p build
	swiftc $^ -o $@

.PHONY: bezel-test keys-test volume-test
bezel-test: build/phone-layout-test
	./build/phone-layout-test
keys-test: build/mac-keys-test
	./build/mac-keys-test
volume-test: build/volume-test
	./build/volume-test
test: bezel-test keys-test volume-test
endif

test: .venv/ready build/hello build/dynamic
	$(PY) -m unittest -v

build/root/lib/ld-musl-aarch64.so.1: build/hello.o
	mkdir -p build/root/lib
	ld.lld -shared -e _start $< -o $@

test: build/root/lib/ld-musl-aarch64.so.1

.PHONY: firmware-info
firmware-info:
	$(PY) firmware.py phone
	$(PY) firmware.py pc
firmware-info: .venv/ready

.PHONY: reference
reference: .venv/ready build/hello
	sh build-reference.sh
	$(PY) macmony.py --root build build/ref/unicorn/msh / /hello hello 'Macmony 经 Droidmony 加载成功'

.PHONY: recovery-test
recovery-test:
	@set -e; for device in phone pc; do \
	    result=$$(sh run.sh "$$device" /bin/sh -c 'echo Macmony-$$((6*7))'); \
	    test "$$result" = Macmony-42; echo "$$device $$result"; \
	done

.PHONY: app
app: reference
	$(PY) -m pip install pyinstaller==6.16.0
	sh App/pack.sh
	sh App/build.sh
