# vendor/ingot.mk — build an application (or a package's test host) from the
# packages `ingot install` put in vendor/. Installed by the client; do not edit
# (the next install overwrites it). The successor of the framework's
# framework.mk.
#
# An application's Makefile:
#
#     include vendor/ingot.mk
#
# It then gets:  make [OS=darwin|linux ARCH=arm64|x86_64]  → bin/$(APP_BIN)-<os>-<arch>,
# and the helper targets bin-path, sources, packages, objects and clean.
#
# What gets built is what is installed: vendor/autoload.mk (written by
# `ingot install` from ingot.lock) lists the packages, dependencies first, the
# platform package of each target, the active bridges and the merged
# per-thread state (vendor/.ingot/include/tvars.inc). Choosing fewer packages
# means requiring fewer (`ingot require` / ingot.toml).
#
# Variables an application may set before the include:
#   APP_ROOT   where app/, routes/, database/ live (default: .)
#   APP_DIRS   the application's source directories (default: app routes database)
#   APP_BIN    the binary's base name (default: ingot)
#   AS, LD, CROSS   toolchain overrides
#
# Sources: Foo.s is architecture-neutral data; Foo.<arch>.s holds one CPU's
# instructions. A package's sources are its src/ minus src/Bridge/; a bridge
# src/Bridge/<Other>/ is built when autoload.mk lists it.

INGOT_VENDOR ?= vendor
ifeq ($(wildcard $(INGOT_VENDOR)/autoload.mk),)
  $(error No $(INGOT_VENDOR)/autoload.mk. Run `ingot install`)
endif
include $(INGOT_VENDOR)/autoload.mk

HOST_OS   := $(shell uname -s | tr '[:upper:]' '[:lower:]')
HOST_ARCH := $(shell uname -m | sed -e 's/^aarch64$$/arm64/' -e 's/^amd64$$/x86_64/')

OS   ?= $(HOST_OS)
ARCH ?= $(HOST_ARCH)
TARGET := $(OS)-$(ARCH)

ifeq ($(filter $(TARGET),$(INGOT_TARGETS)),)
  $(error Target '$(TARGET)' is not installed (installed: $(INGOT_TARGETS)). Run `ingot targets add $(TARGET)`, or use OS= ARCH=)
endif

APP_ROOT ?= .
APP_DIRS ?= app routes database
APP_BIN  ?= ingot

# --- toolchain --------------------------------------------------------------
ifeq ($(OS),darwin)
  AS_FLAGS := -arch $(ARCH) -c
  LD_FLAGS := -arch $(ARCH)
else
  # Cross-assemble when the target is not the machine we are on.
  ifeq ($(HOST_OS)-$(HOST_ARCH),$(TARGET))
    CROSS ?=
  else ifeq ($(ARCH),arm64)
    CROSS ?= aarch64-linux-gnu-
  else
    CROSS ?= x86_64-linux-gnu-
  endif
  AS_FLAGS :=
  LD_FLAGS := -static -e _start
endif
# make predefines AS (and sometimes LD); only an explicit AS=/LD= should win.
ifneq ($(filter default undefined,$(origin AS)),)
  AS := $(if $(filter darwin,$(OS)),clang,$(CROSS)as)
endif
ifneq ($(filter default undefined,$(origin LD)),)
  LD := $(if $(filter darwin,$(OS)),clang,$(CROSS)ld)
endif

# --- packages ---------------------------------------------------------------
# The installed packages (dependencies first), then this target's platform.
PKG_DIRS := $(INGOT_PACKAGES) $(INGOT_PLATFORM_$(TARGET))

# -I: every active bridge's own include/ (a bridge may override a raw
# package's host header), then each package's include/ and
# include/arch/<arch>/, the merged per-thread state, the application.
INCLUDES := $(foreach b,$(INGOT_BRIDGES),$(if $(wildcard $(b)/include),-I $(b)/include)) \
            $(foreach p,$(PKG_DIRS),$(if $(wildcard $(p)/include),-I $(p)/include) $(if $(wildcard $(p)/include/arch/$(ARCH)),-I $(p)/include/arch/$(ARCH))) \
            -I $(INGOT_VENDOR)/.ingot/include -I $(APP_ROOT)

# --- sources ----------------------------------------------------------------
# Each package's src/ (minus src/Bridge/), then the active bridges; sorted
# per directory, so the link order never depends on the file system.
PKG_SRC := $(shell for d in $(PKG_DIRS); do [ -d "$$d/src" ] || continue; \
              find "$$d/src" -path "$$d/src/Bridge" -prune -o \( -name '*.s' ! -name '*.*.s' -o -name '*.$(ARCH).s' \) -print | LC_ALL=C sort; done; \
              for b in $(INGOT_BRIDGES); do \
              find "$$b" \( -name '*.s' ! -name '*.*.s' -o -name '*.$(ARCH).s' \) -print | LC_ALL=C sort; done)
PKG_OBJ := $(patsubst %.s,build/$(TARGET)/%.o,$(PKG_SRC))
PKG_INCS := $(shell find $(addsuffix /include,$(INGOT_PACKAGES) $(foreach t,$(INGOT_TARGETS),$(INGOT_PLATFORM_$(t)))) -name '*.inc' 2>/dev/null) \
            $(INGOT_VENDOR)/.ingot/include/tvars.inc $(INGOT_VENDOR)/autoload.mk

# The application's sources, compiled to build/<target>/app/
APP_PATHS := $(wildcard $(addprefix $(APP_ROOT)/,$(APP_DIRS)))
APP_SRC  := $(if $(APP_PATHS),$(sort $(shell find $(APP_PATHS) -name '*.s' ! -name '*.arm64.s' ! -name '*.x86_64.s' ! -name '*.riscv64.s')) \
            $(sort $(shell find $(APP_PATHS) -name '*.$(ARCH).s')))
APP_OBJ  := $(patsubst $(APP_ROOT)/%.s,build/$(TARGET)/app/%.o,$(APP_SRC))
APP_INCS := $(if $(APP_PATHS),$(shell find $(APP_PATHS) -name '*.inc'))

SOURCES  := $(PKG_SRC) $(APP_SRC)
OBJECTS  := $(PKG_OBJ) $(APP_OBJ)
BIN      := bin/$(APP_BIN)-$(TARGET)

$(BIN): $(OBJECTS)
	@mkdir -p bin
	$(LD) $(LD_FLAGS) -o $@ $(OBJECTS)
	@echo "  built $@ ($$(wc -c < $@ | tr -d ' ') bytes)"

build/$(TARGET)/app/%.o: $(APP_ROOT)/%.s $(PKG_INCS) $(APP_INCS)
	@mkdir -p $(dir $@)
	$(AS) $(AS_FLAGS) $(INCLUDES) -o $@ $<

build/$(TARGET)/%.o: %.s $(PKG_INCS)
	@mkdir -p $(dir $@)
	$(AS) $(AS_FLAGS) $(INCLUDES) -o $@ $<

# Every object, without linking (package:check reads their symbols).
objects: $(OBJECTS)

# Print the objects (package:check builds only its own).
objects-list:
	@echo $(OBJECTS)

# Print the binary path for a target (used by ./anvil and the tests).
bin-path:
	@echo $(BIN)

# Print the source files for a target (used by ./anvil about).
sources:
	@echo $(SOURCES)

# Print the package directories this target builds, in link order.
packages:
	@echo $(PKG_DIRS)

clean:
	rm -rf build bin/$(APP_BIN)-*

.PHONY: clean bin-path sources packages objects objects-list
