# The DWC3 controller here is dual-role (role from the PM6150 Type-C port) and
# can register its UDC *after* stage-1's SetupGadgetMode runs. That task binds
# to `Dir.children("/sys/class/udc").first`, so if it runs too early the gadget
# (and usb0) never comes up and DHCPD hangs stage-1.
# Make SetupGadgetMode wait until a UDC exists.
class Tasks::WaitForUDC < SingletonTask
  def initialize()
    add_dependency(:Mount, "/sys")
    add_dependency(:Files, "/sys/class/udc/*")
    Tasks::SetupGadgetMode.instance.add_dependency(:Task, self)
  end

  def run()
    log("UDC available: #{Dir.children("/sys/class/udc").join(", ")}")
  end
end
