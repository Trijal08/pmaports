# Completely replace the PATH variable set by Alpine in /etc/profile instead
# of appending or prepending because we want to get rid of the sbin and
# /usr/local directories to comply with the LFSH.
#
# This has to be declared in profile.d and not /etc/environment because Alpine
# declares the path in /etc/profile in aports and that is sourced later than
# /etc/environment.
export PATH="$HOME/.local/bin:/usr/bin"
