program p
  integer(8) :: n, i, a
  character(20) :: s
  call get_command_argument(1, s); read(s,*) n
  a = 0
  do i = 0, n-1
    a = mod((a + 3) * 7, 1000003_8)
  end do
  print *, a
end program
